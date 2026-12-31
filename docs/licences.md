# The licences the app lists

Settings > Licenses lists the app's own licence and that of every part someone
else wrote, each with its version, the licence it is used under and the text.
The list is made as the app is built, of what that build is made of, and nothing
of it is in the repository: a phase of the Xcode project, "List the licences",
has `tools/licenses.py` write `Licenses.json` into the bundle (`make licenses`
writes the same list to `build/Licenses.json`), and `ios32/LicenseEntry.swift`
reads it from there. So an update of a crate, of Rust or of a submodule changes
the list by itself, with nothing to copy, nothing to write down and no check that
stops until somebody has.

Where each part's version and text come from:

- **The crates of `rust/Cargo.lock`** that are not the workspace's. One is listed
  because it is in the lock: its version is the lock's, its licence the one its
  `Cargo.toml` publishes, and its text that licence's file in cargo's own copy of
  its source (`~/.cargo/registry/src`), which the phase before, "Build the Rust
  core", has fetched. Offered under a choice, it is used under the one that asks
  least of an app that ships it compiled (`PREFERRED` in the tool).
- **The Rust standard library**, which `libios32_core.a` carries: the version
  `rustc --version` says and the notices that toolchain has (next section).
- **Everything else** has an entry in `licenses/licenses.toml`, for no file of
  theirs says it in a form to read: the app itself (`LICENSE-APPSTORE.md`,
  `TRADEMARKS.md` and `LICENSE`, shown in that order), capstone and libffi, whose
  texts and versions are read from their submodules, and the libxml2 the bundle
  ships as guest code. An entry says what the app does with the part, the licence
  it is used under, and the files its text and version are in.

The libraries and frameworks the project links from the SDK are iOS's own and
need no notice; the manifest lists them too, so that a new one is looked at.

## The Rust standard library's notices

The toolchain's `share/doc/rust/COPYRIGHT-library.html` is megabytes: hundreds of
crates, most of it the same licences again. The tool takes its text, narrows it
and condenses it. Of the crates, it keeps those the app carries: the ones std
depends on in the library's own `Cargo.lock` that the toolchain's standard library
for `aarch64-apple-ios` and `-sim` has, at the versions that lock pins -- some ten,
where the notices also list the tools that make the library's source, clap and
regex, and other targets' crates, SGX's, UEFI's, wasm's. The few the notices leave
out, among them crates std's backtraces are read with, are given from the
toolchain's own copy of their source (`lib/rustlib/src/rust/library/vendor/`, of
the `rust-src` component `rust-toolchain.toml` names). Then each notice keeps its
own lines, and a licence's standard text is printed once: some 36 KB. The
library's own terms and its in-tree files' are kept whole, with the texts of the
licences those files are under.

The layout of those files is Rust's to change. The notices of a release the tool
cannot read as they are laid out are listed whole, which is more than the app
carries and lacks nothing of it, and the build's log has a warning that says what
was not as expected.

## libxml2's notices

libxml2's `Copyright` file covers every file but those with a notice of their
own; the head comments of the ones the guest library is built from (dict.c,
hash.c and list.c) are copied from the release into `licenses/sources/libxml2/`
and shown after it.

## Adding or updating a dependency

An update needs nothing here, and neither does a new crate. A part of a new kind
-- a folder under `third_party/`, a library in `ios32/GuestLibraries/`, a library
or framework in the project's link flags -- needs an entry in
`licenses/licenses.toml`, whose head says what one has:

```bash
python3.14 tools/licenses.py    # what of the app no entry covers; exit 1 if anything
```

The suite asks the same (`check_the_licenses_cover_what_the_app_is_made_of`), and
holds `LICENSE` to the GPL's text as the FSF publishes it, which is never edited
(by its MD5).

The tool needs Python 3.11 or later, for `tomllib`, and fetches nothing itself. A
crate cargo has not fetched, or no `rustc`, is an error and stops the build: there
would be a part of the app with no notice.
