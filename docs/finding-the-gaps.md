# Finding what is unimplemented, without running anything

An emulator has to answer what any app links, not what one app happens to
reach. Asking a crash is the slowest possible way to find that out: the guest
traps on an import with no bridge, the thread dies, and whatever UIKit was in
the middle of raises — one symbol per round trip. Everything below answers the
question offline.

## The four tools, and what each is for

| | asks | answers |
|---|---|---|
| `tools/census.py --simulator` | every app installed in the launcher | which of its imports have no written answer, grouped by family |
| `tools/simd_census.py` | every app under `apps/` | which VFP/NEON *forms* the lowering drops, ranked by how many instructions each is -- with what no armv7 core executes, and (`--swept`) what only the linear sweep reached, set apart as data |
| `python3 -m tools.m32.closure APP --all` | one binary | which imports *one entry point* can reach, following calls and selectors |
| `python3 tools/generate_bridges.py --report` | the SDK headers | how much of each framework the generator could take, and why it refused the rest |

The census is the standing inventory. Its SIMD sibling is the same question
asked of the decoder instead of the bridges, and it is a separate tool because
the answer is not a symbol: a stem lowered in one shape and refused in another
counts as present to any list of names. The closure is what to run when a
particular screen dies and the question is which of the app's imports that
screen could possibly have reached. The generator's report is where to look
before hand-writing anything: a name in `docs/generated_bridges_refused.txt` has a
reason beside it, and the reason is usually a shape rather than a symbol.

## Two things the census has to know, and did not

**An app carries its own runtime.** A Swift app of 2016 ships fifteen dylibs
or so beside its executable, and the loader resolves every mangled overlay
entry against them at load time. A census that does not know that counts them
all as gaps: hundreds for such an app, most of them symbols the app had
brought with it.

**Those dylibs keep their names in the export trie, not the symbol table.**
`nm -gU` on libswiftFoundation lists eleven names. `dyld_info -exports` lists
seventeen hundred. Reading the wrong one leaves the subtraction above doing
almost nothing.

With both fixed, such an app's list falls by a third or more, and its libc
family to a third of what it was -- a list small enough to work through.

## What the families mean

```
--- C++ library      symbols the app expected from libstdc++, which iOS dropped
--- libc and other   POSIX, mach, the objc runtime, and framework C by another name
--- frameworks       a C entry point in a framework the generator does or does not read
--- C++ exceptions   the type-info vtables a throw needs
```

A framework that appears in *neither* the generator's list nor its list of
deliberate omissions is named at the top of the census, with the rule for
deciding which list it belongs in: an Objective-C framework goes in `WHOLESALE`
with the reason, anything with a C surface goes in `FRAMEWORKS` and is read.

That check named eleven at once. Two had a C surface and are now read (ImageIO,
MobileCoreServices); the other nine are classes reached by name and are written
down as such.

## The order that works

1. Run the census. Fix what it says about the *tools* first — a wrong inventory
   sends every later decision the wrong way.
2. Take whole frameworks before single names. The generator reads a header and
   emits every function whose shape it understands; adding a framework to its
   list is one line and was worth a hundred and ten functions.
3. Read `generated_bridges_refused.txt` before hand-writing. A pointee laid out
   differently is copied now -- one element, or as many as an adjacent count
   argument names -- so what is left under "pointee is not laid out the same"
   says which field stopped it: a function pointer, a union, a pointer the
   callee may set to host memory. Such a refusal is answerable by a person who
   reads the header, as a context that is a plain array of words was: the
   host's own CommonCrypto can work on the guest's bytes where they sit.
4. Hand-write what is left, in families. The objc runtime half of an analytics
   SDK is eleven calls that arrive together; the POSIX half is fifteen.

## What the phone still finds that none of this does

The census reads imports. It cannot see:

- **A bridge that answers wrongly.** `getObjects:range:` was answered, and
  answered by writing host pointers into a guest buffer.
- **A missing method on a class this side owns.** Those are selectors, not
  imports.
- **An instruction that lowers to the wrong thing.** `vshl` and its 2,769
  neighbours were found offline, by `simd_census.py`, because a refusal is
  visible in the record. A *wrong* lowering is not: a by-scalar `vmul` that
  ruins every song a guest decodes lowers to a perfectly valid instruction,
  just not the one the guest wrote. Those are found by running the encoding against real
  hardware, which is what `tests/run_tests.py` does with the arm64 this builds
  on.

So the loop is both: the censuses to know what is missing, and the phone to
find what is wrong.
