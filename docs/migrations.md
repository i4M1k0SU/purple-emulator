# Migrations

What a host does to the files an earlier host left. Purple Emulator has not
been released, so every one of these is temporary. They go once the devices
it ran on have been through them.

## Where they are

The host-side migrations are in one file,
`core/host/guest_runtime/migrations.mm`. Every call into a migration, here or
anywhere else, is a line marked `MIGRATION:`:

```bash
grep -rn 'MIGRATION:' core ios32 tools tweak
```

| # | What it moves | Since | Function | Called from |
| --- | --- | --- | --- | --- |
| 1 | `data/<id>/documents`, `data/<id>/library` → `Documents`, `Library` | 7d163ae | `migrateGuestDirectories` | `runtime_launch.mm`, before `setGuestContainer` |
| 2 | `mods/<id>/documents`, `mods/<id>/library` → `Documents`, `Library` | 7d163ae | `migrateGuestDirectories` | same |
| 3 | `data/<id>/Library/Keychain` → `data/<id>/Keychain` | d5b020c | `migrateGuestDirectories` | same |
| 4 | `Documents/lib/vN/*.i32` and `Documents/lib/*.i32` → `images/lib/*.i32`, then removes `Documents/lib` and re-points `images/X_app/Frameworks` links from `../../../lib` to `../../lib` | d5b020c, and the move to images/lib after it | `migrateSharedLibraryStore` | `image_store.mm`, `sharedLibraryDirectory` |
| 5 | `apps/X.app/guest.i32` and `X.app/Frameworks/*.i32` → `images/X_app/` | d5b020c | `moveImagesOutOfBundles` | `runtime_catalog_install.mm`, the catalog (with the `sharedLibraryDirectory()` call before it) |
| 6 | Deletes `Library/<id>`, where a guest's Library was before it moved under `data`, when an app is deleted with its data | before the tree was versioned | `removeGuestData` (Swift) | `ios32/LauncherModel.swift` |
| 7 | Deletes a `guest.i32` that a bundle carries inside itself before the crawl stages it | d5b020c | `stage` | `tools/compat/crawl.py` |
| 8 | On a device with the add-on: `X.app/Guest/X.app`, an app inside the bundle an earlier package made of it, → `X.app`, with the bundle beside it, and tells LaunchServices | the first packages, up to f0263a0 | `StandaloneUnwrap`, `unwrapTheApps` | `tweak/PurpleAddonInstall.x`, as `installd` starts, which `tweak/layout/DEBIAN/postinst` has it do |

1 to 3 run at each launch, on the app being launched. 4 runs once per process.
5 runs each time the catalog is read; it costs one stat per app when there is
nothing to move. When an old and a new name are both there, which only happens
if someone makes one by hand, the new one is kept and the old one is left
alone. A move that fails is logged (`ios32: migration: ...`) and leaves the
old directory where it was.

## Removing them

1. Delete `core/host/guest_runtime/migrations.mm` and its `#include` in
   `core/host/guest_runtime.mm`.
2. Delete each `MIGRATION:` line and the call under it:
   - `migrateGuestDirectories(app.identifier);` in `runtime_launch.mm`;
   - `migrateSharedLibraryStore(fm, dir);` in `image_store.mm`;
   - `sharedLibraryDirectory();` and `moveImagesOutOfBundles(fm, user_root);`
     in the catalog;
   - `"Library"` in `removeGuestData`'s list (keep `"Documents/data"` and
     `"tmp"`);
   - the `(bundle / "guest.i32").unlink(...)` line in `crawl.py`'s `stage`;
   - in `tweak/`: `unwrapTheApps` and all of `%ctor` in `PurpleAddonInstall.x`
     (Logos makes one of its own), `StandaloneUnwrap` with `--unwrap` in
     `standalone/`, and the last command of `postinst`.
3. `check_an_app_of_an_earlier_package_is_put_back` in
   `tests/checks/standalone.py` goes, and `check_migrations_are_in_one_place` in
   `tests/checks/runtime.py`. Drop the migration lines there from
   `check_the_container_halves_are_spelled_as_a_phone_spells_them` and
   `check_images_live_outside_the_bundle`. Each says which.
4. Delete this file and its line in `docs/README.md`.

## Not migrations, though they look like it

- **`setting.frameRate` is the system information switch's saved value.** The
  switch was 「フレームレートを表示」 and is 「システム情報を表示」; the value
  says what it said, whether the readout over a running app is shown, so the
  key is kept and nothing is moved (`systemInfoKey` in
  `ios32/SettingsModel.swift`).
- **`setting.quarantine` 0 was the 16 MB step**, which 設定 no longer offers.
  The steps that remain kept their numbers (48 MB is 1, 128 MB is 2), and a
  saved number with no case reads as the default in `saved()`, so a phone that
  chose 16 MB has 48 MB and the 0 stays where it is until the next choice
  (`enum Quarantine` in `ios32/SettingsModel.swift`).
- **`setting.audioBackend` keeps its numbers**, 0 for OpenAL and 1 for
  AVAudioEngine, though 設定 now lists AVAudioEngine first: the cases are
  declared in the picker's order with the numbers written out
  (`enum AudioBackend` in `ios32/SettingsModel.swift`), so a saved choice
  means what it meant and nothing is moved.
- **`setting.appsLayout` is no longer read.** It was the choice between the
  grid and the list, and the list is gone; a phone that chose the list keeps
  the number under that key, which nothing asks, and has the grid.
- **An image with no `source.plist` is taken as its bundle's** (`imageMatchesBundle`).
  Migration 5 relies on this, and so does `crawl.py`, which stages its cached
  images without a record. If it goes, `crawl.py` has to write `source.plist`
  itself.
- **Library images an earlier host named by the digest alone**
  (`images/lib/DIGEST.i32`). Nothing reads that name specially: an app's link
  still resolves to it, and it is removed like any other entry once no link
  points at it. The libraries' images become `NAME-DIGEST.i32` the next time the
  app is converted. The mod and shipped library images an earlier host put in
  `images/lib` are linked from nowhere. The first collection removes them, and
  each is built again in `images/mods/<id>` or `images/system` the next time it
  is loaded.
- **Images from before the substitution table** (`off_standin == 0`): the
  `!hdr->off_standin` early return in `imageIsCurrent`, the "predates the
  stand-in table" line in the boot log, and `Image::hasSubstitutionTable`.
  Since lowering revision 8, every image the launcher accepts was written with
  a table, so these branches are never taken. They can go with the
  migrations, together with the notes in `image.h` that describe such images.
