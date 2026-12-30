# The `.i32` image format

An `.i32` image is what Purple Emulator runs instead of a Mach-O. The
converter resolves everything the loader would otherwise have to work out from
the Mach-O: the segments, the binds, the exports, and the lowering of every
instruction to a fixed-size IR record. All of it is written out as flat
tables. The runtime maps the file and never parses a Mach-O.

| | |
| --- | --- |
| Definition | `core/include/ios32/image.h` (`ImageHeader` and the records), `core/include/ios32/ir.h` (`Record`), `core/include/ios32/standins.h` (`StandinEntry`) |
| Writer on the device | `rust/crates/ios32-core/src/build.rs` (`ios32_image_build`) |
| Writer on a Mac | `tools/m32/image.py` (`python3 -m tools.m32.image BINARY -o OUT.i32`) |
| Reader | `core/src/image.cpp` (`ios32::Image`) |
| The packed form | `rust/crates/ios32-image/src/packed.rs` |
| The parts of both that only compute | `rust/crates/ios32-image`, behind `core/include/ios32/rust/image.h` |

The two writers produce the same bytes for the same binary. The suite compares
them byte for byte (`check_build_image` and the image manifest).

What a device keeps is an image packed; see "The packed form". The rest of
this file is about the image itself, which is what both writers are compared
on and what every tool here reads.

## Where images are kept on the device

| Path | What |
| --- | --- |
| `Documents/images/X_app/guest.i32` | The image of `Documents/apps/X.app`. `.app` becomes `_app`, so the only thing called `X.app` is the app. |
| `Documents/images/X_app/source.plist` | What the image was built from: the executable's name, `size`, `modified` and `sha256`. A replaced bundle is noticed by it; see `imageMatchesBundle`. |
| `Documents/images/X_app/Frameworks/NAME.i32` | A relative link, `../../lib/NAME-DIGEST.i32`, for each library in the bundle's `Frameworks` (`libX.dylib` becomes `libX.i32`, `X.framework` becomes `X.framework.i32`). |
| `Documents/images/X_app/Libraries/PATH.i32` | The same for each library the bundle has elsewhere (a `.dylib` or a `.so` with 32-bit ARM code in it), under its path in the bundle: `modules/a.dylib` becomes `modules/a.dylib.i32`, a link to `../../../lib/a-DIGEST.i32`. |
| `Documents/images/lib/NAME-DIGEST.i32` | A library an app ships, shared by every app that ships the same one. |
| `Documents/images/mods/<id>/NAME-DIGEST.i32` | A dylib from `mods/<id>/dylib`, converted by the launch that injects it. |
| `images/tweaks/NAME-DIGEST.i32` | In a standalone app alone: a tweak the jailbreak has installed for it, converted by the launch that loads it (`docs/addon.md`). |
| `Documents/images/system/NAME-DIGEST.i32` | A library the launcher ships (`kShippedLibraries`, libxml2 so far), converted the first time an app is started with it: one that asks for a function the host's libxml2 has no answer for here, or any that links it when Bundled is chosen. |

Every library image is called `NAME-DIGEST.i32` (`storedLibraryName`). NAME
is the library's file name without `.dylib`, or the framework's directory
name, the same name the app's link has. DIGEST is the first 16 bytes of the
SHA-256 of the library's Mach-O, in hex. A library that differs by a byte gets
an entry of its own. Two apps that ship the same bytes under different names
get one entry each.

`images` is excluded from backup, whole and in one place (`makeImagesRoot`).
The catalog sets the exclusion each time it reads the list, so an `images`
that was deleted comes back excluded. `lib`, `mods`, `tweaks` and `system` cannot be
mistaken for an app's directory, since those all end in `_app`. An image whose
`version` or `lowering` is not this host's, or that is not packed as this host
packs one, is converted again. That applies to
the app's image and to each library image. So is an app whose bundle ships a
library while `images/X_app` has no `Frameworks` directory: the conversion
always makes one, so its absence means the image was put there some other way
(`crawl.py` stages a cached `guest.i32` alone) and the libraries were never
converted. The same holds of `Libraries` and a library elsewhere in the bundle
(`looseLibraries`). What becomes of each at a launch is in `docs/bridge.md`, "An
app's own libraries".

### Removing what nothing uses

`lib`, `mods`, `tweaks` and `system` are each made by the first image kept
there (`storeLibrary`) and removed with the last, so none of them stands empty.

- **`images/X_app`** goes with its app (`removeApp`), or when the catalog finds
  its bundle gone (`pruneOrphanImages`). So does the app's bundle overlay in
  `Library/overlays/<id>`, which holds no image but second names of the
  bundle's files, and with them the bundle's bytes (`pruneOrphanOverlays`).
- **`images/lib`**: an entry goes when no link of an `images/X_app`, in its
  `Frameworks` or its `Libraries`, points at it (`collectUnusedLibraries`). This reads only links, so it costs
  milliseconds. It runs only after something that can drop a link: a
  conversion (which makes the app's links afresh), `removeApp`, and a
  `pruneOrphanImages` that removed a directory. It is skipped while a
  conversion is under way, because a conversion writes its entries before it
  links them; the conversion collects when it ends. Part files go too.
- **`images/mods/<id>`**: each launch keeps the entries it loaded and removes
  the rest, so a dylib that was taken out or changed leaves nothing behind.
  The directory goes when nothing is left. The catalog also removes
  `images/mods/<id>` once `mods/<id>/dylib` holds no dylib, for an app that is
  never launched again.
- **`images/system`**: loading a shipped library removes the other entries of
  the same NAME, which are builds this launcher no longer ships.

## Conventions

- Little-endian throughout. Every field is a `uint32_t` unless noted, and
  records are packed (`#pragma pack(1)`).
- Every `off_*` is a byte offset from the start of the file, except
  `*_name_off`, `sym_off`, `lib_off` and `off_install`. Those are offsets into
  the string table.
- Addresses are guest addresses, the Mach-O's own `vmaddr`s.

## File layout

In file order:

| Part | Size | Located by |
| --- | --- | --- |
| Header | 128 | offset 0 |
| Segments | `n_seg` × 24 | `off_seg` |
| Sections | `n_sect` × 16 | `off_sect` |
| Binds | `n_bind` × 16 | `off_bind` |
| Function starts | `n_func` × 4 | `off_func` |
| Initialisers | `n_init` × 4 | `off_init` |
| Exports | `n_export` × 8 | `off_export` |
| Rebases | `n_rebase` × 4 | `off_rebase` |
| String table | `sz_str` | `off_str` |
| (zero padding to a multiple of 16) | | |
| IR code | `n_code` × 16 | `off_code` |
| PC map | `n_pcmap` × 4 | `off_pcmap` |
| Substitution table | 4 + count × 8 | `off_standin` |
| (zero padding to a multiple of 16) | | |
| Segment payloads | | each segment's `data_off` |

## Header (128 bytes)

| Offset | Field | Meaning |
| --- | --- | --- |
| 0 | `magic[8]` | `IOS32IMG`, no terminator |
| 8 | `version` | The format version, `kImageVersion` (5). The reader refuses any other. |
| 12 | `flags` | bit 0 `kFlagEntryThumb`: the entry point is Thumb |
| 16 | `entry` | The entry point, Thumb bit cleared; 0 for a library |
| 20 | `vm_base` | Lowest `vmaddr` of any segment |
| 24 | `vm_size` | Span from `vm_base` to the end of the highest segment |
| 28, 32 | `n_seg`, `off_seg` | Segments |
| 36, 40 | `n_sect`, `off_sect` | Sections |
| 44, 48 | `n_bind`, `off_bind` | Binds |
| 52, 56 | `n_func`, `off_func` | Function starts |
| 60, 64 | `n_init`, `off_init` | Initialisers |
| 68, 72 | `off_str`, `sz_str` | String table |
| 76, 80 | `n_code`, `off_code` | IR records |
| 84 | `pcmap_base` | The guest address PC-map slot 0 stands for |
| 88, 92 | `n_pcmap`, `off_pcmap` | PC map |
| 96, 100 | `n_export`, `off_export` | Exports (since version 3; an executable's since 4) |
| 104, 108 | `n_rebase`, `off_rebase` | Rebases (since version 3) |
| 112 | `off_install` | The library's install name; 0 for an executable, which is how the two are told apart |
| 116 | `lowering` | Which lowering built the IR, `kLoweringRevision` (12). The launcher converts again when it differs. |
| 120 | `cpu_subtype` | The low byte of the slice's cpusubtype: 6 armv6, 9 armv7, 11 armv7s. Reported, never acted on. |
| 124 | `off_standin` | Substitution table |

## Records

**Segment** (24 bytes): `vmaddr`, `vmsize`, `data_off` (file offset of the
segment's bytes), `data_size`, `prot` (1 read, 2 write, 4 execute), `name_off`.
The loader maps `vmsize` at `vmaddr` with `prot` and copies `data_size` bytes
from `data_off`. The rest is zero.

**Section** (16 bytes): `addr`, `size`, `seg_name_off`, `sect_name_off`.

**Bind** (16 bytes): `addr` (the pointer slot), `sym_off` (the symbol),
`lib_off` and `flags`. `lib_off` names the library: its install name, or
`self`, `main-executable` or `flat-namespace` for the special ordinals. The
flags are:

- 1 `kBindLazy`.
- 2 `kBindWeakCoalesce`: defined in this image, and the slot already holds the
  definition. The loader must not overwrite it.
- 4 `kBindWeakImport`: may be missing, and then resolves to null.

What a slot that is neither lazy nor coalesced holds is added to the symbol. In a
library, a name looked up flat (every name of one that was linked flat) is not put
into its slot even where the library defines it: another image may have it first,
which the loader knows.

Binds are sorted on the whole record, so the order strings are interned in is
part of the format.

**Function start** (4 bytes): an address from `LC_FUNCTION_STARTS` that falls in
a code range, with bit 0 set for Thumb.

**Initialiser** (4 bytes): one `__mod_init_func` entry.

**Export** (8 bytes): `sym_off`, `addr`. Sorted by `sym_off`, which is not
alphabetical, so a lookup is a scan.

**Rebase** (4 bytes): an address holding a pointer into the image. A library
loaded away from its `vmaddr` has the slide added at each of these: what its rebase
stream names or, in a library of before iPhone OS 3.1, its local relocations and the
pointers the indirect symbol table calls local, and the coalesced slots. An
executable is loaded where it was linked and never slides.

**String table**: NUL-terminated strings, each stored once. Offset 0 is the
empty string.

**IR record** (`struct Record`, 16 bytes): `op` (u16), `cond` (u8), `flags` (u8),
`rd`, `rn`, `rm`, `rs` (u8 each), `imm` (u32), `shift_type`, `shift_amt`,
`size` (2 or 4, the guest instruction's length), `extra` (u8 each: the LDM
mode, the barrier kind, and so on). The `op` values and the `IF_*` flags are in
`ir.h`. `IF_ABSOLUTE` marks a PC-relative form that the converter has already
resolved: `imm` is the address.

**PC map** (4 bytes per slot): slot *i* stands for the guest address
`pcmap_base + 2*i`. It holds the index of the IR record for the instruction
starting there, or `0xFFFFFFFF` (`kNoRecord`). The map covers `__text` and the
stub sections beyond it.

**Substitution table**: a u32 count, then that many `StandinEntry` records
(`addr` with the Thumb bit, `id` a `StandinId`). These are guest functions this
host answers itself instead of interpreting them; see `standins.h`. The table is
written even when empty: a count of 0 means the converter looked and found
nothing.

**Payloads**: each segment's file bytes, with pointers to the image's own
definitions already filled in.

## What the reader refuses

An image is checked once, as it is opened, and nothing reads it before
(`ios32_image_check`). In order:

| Refusal | When |
| --- | --- |
| `image truncated` | The file is shorter than a header. |
| `bad magic (not an .i32 image)` | The first eight bytes are not `IOS32IMG`. |
| `image version N, expected 5` | `version` is not `kImageVersion`. |
| `image tables out of bounds` | A table's `off_*` and count run past the end of the file. |
| `image segment payload out of bounds` | A segment's `data_off` and `data_size` do. |
| `image string table is not terminated` | The last byte of the string table is not NUL. |

The C++ check looks at the segments, the sections, the binds, the function
starts, the initialisers, the string table, the code and the pc map; the Rust
one also at the exports and the rebases, and makes the last two refusals,
which the C++ does not. The substitution table's count is in the file and not
in the header, so it is bounded where it is read (`Image::substitutionCount`),
and an offset into the string table is bounded by `Image::str`.

## The packed form

An image is 8.5 times its app's `__text`: a record takes 16 bytes for an
instruction of 3.3 on average, and the PC map 4 bytes for every 2. A device
keeps it compressed, which leaves about a fifth: 209 MB came to 37, 104 to 20,
10 to 2.6. `ios32_image_pack` compresses what the build made on its way to the
file.

| Part | Size | |
| --- | --- | --- |
| `magic[8]` | 8 | `IOS32PAK` |
| `version` | 4 | `kPackedVersion` (1): this layout, and LZFSE |
| `block` | 4 | How much of the image a block holds: 262144 |
| `image_size` | 4 | |
| `n_block` | 4 | |
| `n_standin` | 4 | The count the image's substitution table begins with, for `imageIsCurrent` |
| `spare` | 4 | 0 |
| `image` | 128 | A copy of the image's header, for what the catalog asks of every app |
| Block lengths | `n_block` × 4 | |
| Blocks | | One after another. A block as long as what it holds is stored as it is. |

An image is read in place, so `Image::open` expands a packed one into a file
and maps that (`Image::expand`). The file has no name, so it goes with the
process however that ends, and its pages are the system's to write out, as an
unpacked image's were: they are not in the process's footprint. It takes the
image's whole size of the device's storage while the app runs, and a launch
that does not have it is refused with a sentence that says so.

Blocks are expanded on every core at once. On an iPad with an A9X, by a program
that does what `Image::open` does, with nothing of the file in memory:

| Image | Opened unpacked | Opened packed | ...with the file closed once it is mapped |
| --- | --- | --- | --- |
| 10 MB | 32 ms | 19 ms | 39 ms |
| 57 MB | 142 ms | 90 ms | 222 ms |
| 104 MB | 262 ms | 164 ms | 420 ms |
| 209 MB | 494 ms | 313 ms | 835 ms |

The last column is why the file stays open: closing it has the system write all
of it out first. It is emptied before it is closed at the end.

`m32run --image-unpack` turns an image taken off a device into the `.i32` the
tools read, and `--image-pack` the other way. The tools that are handed an
image from a device do it themselves (`tools/packed_image.py`).

## Changing the format

- **A change to the layout or the meaning of a field.** Raise `kImageVersion`
  in `image.h`, `IMAGE_VERSION` in `rust/crates/ios32-image/src/lib.rs` and
  `VERSION` in `tools/m32/image.py`. Every existing image
  becomes unreadable and is converted again.
- **A change to the packed form.** Raise `kPackedVersion` and the crate's
  `PACKED_VERSION`. Every existing image is converted again.
- **A change to what the lowering produces, or to what it can reach.** Raise
  `kLoweringRevision`, the crate's `LOWERING_REVISION` and `LOWERING` together, and add a line saying why beside
  each. The suite checks that the two agree. Rebuild the reference images
  with `make apps`, then `make image-manifest`. `make apps` skips two kinds of
  fixture: images under `build/apps/<bundle id>/`, and a bundle whose name
  holds a space. Rebuild those by name (`make build/apps/<bundle id>/guest.i32`,
  or `python3 -m tools.m32.image` for the spaced one). Check that every line of
  the images' manifest (`make image-manifest`, in the private overlay) changed.
- **A new stand-in.** Neither number changes. The launcher compares the image's
  substitution count with what the binary would get now, and converts only the
  apps that gain one; see `imageIsCurrent`.
