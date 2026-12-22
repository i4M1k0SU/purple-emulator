# A CGFloat under another name

`core/include/ios32/double_selectors.h` answers one question for the message
bridge: when an encoding says `d`, does the guest have eight bytes there or
four? A CGFloat is a `double` on this host and a `float` in a 32-bit guest, so
the encoding cannot tell them apart and `tools/generate_double_selectors.py` asks the
SDK headers instead — a type is a real double when clang says its canonical
type is `double` and nothing about how it was written says CGFloat.

The second half of that test used to read the outermost written name only. This
note is what that missed, what it cost, and what the whole SDK looks like once
the typedefs are followed.

## What it cost

UIKit writes

```c
typedef CGFloat UIWindowLevel NS_TYPED_EXTENSIBLE_ENUM API_UNAVAILABLE(watchos);
```

so `-[UIWindow setWindowLevel:]` takes a `UIWindowLevel`. Clang reports that
parameter as `UIWindowLevel` desugaring to `double`: the canonical type is a
double, and the spelling mentions CGFloat nowhere. Both halves of the old test
passed and the selector went on the real-double list.

A guest that raises a window of its own at `UIWindowLevelAlert` — 2000,
which the constants table already narrows to four bytes correctly — had it
read back as eight: the guest's four became the low half of a double and the
high half came out zero, `5.7175e-315`, which is exactly what `2000.0f`'s bits
are worth read that way, and a denormal that sorts among the level-0 windows
rather than over them. Such an app draws its home screen and then sits under
an empty window that answers `hitTest:` everywhere:

```
window 0x420e83630 key level 5.7175e-315 frame 0,116.225 402x713.55, root UIViewController; middle=UIView
window 0x420dd3080 not key level 0 ... root ...ViewController; middle=UICollectionView
```

The launcher's own chrome sits at level 2001 and kept working, which is why
this looked like a dead guest rather than a broken window: the home screen
appeared, and nothing in it responded.

The same guest on a simulator, built either way, says it in one line. With
the old table its overlay window reads

```
window 0x12a77cfc0 not key level 5.7175e-315 frame 0,116.225 402x713.55, root UIViewController
```

and with the new one, the same window in the same launch reads `level 2000`.

That the *constant* was already right is the part worth keeping: `kSizedConstants`
in `objc_bridge.mm` narrows `_UIWindowLevelAlert` because it was read out of the
SDK the same way, with the same reasoning, one door down. The guest was handed
2000 in four bytes and handed it straight back — and only the return trip
widened it.

## What the typedef chain says

Clang's AST JSON gives a use of a type its outermost spelling and its canonical
type, and never the hop between them. The generator now walks the translation
unit's `TypedefDecl` nodes first, closes the set of names that reach CGFloat,
and treats a written type as CGFloat when the name it reduces to is in that set.
Across the umbrella headers the generator parses, that set is eight names:

| name | written as | declared in |
|---|---|---|
| `CGFloat` | `double`, through the `CGFLOAT_TYPE` macro | CoreGraphics/CGBase.h |
| `CGPDFReal` | `CGFloat` | CoreGraphics/CGPDFObject.h |
| `MKZoomScale` | `CGFloat` | MapKit/MKGeometry.h |
| `UIFontWeight` | `CGFloat` | UIKit/UIFontDescriptor.h |
| `UIFontWidth` | `CGFloat` | UIKit/UIFontDescriptor.h |
| `UIScrollViewDecelerationRate` | `CGFloat` | UIKit/UIScrollView.h |
| `UICollectionLayoutSectionOrthogonalScrollingDecelerationRate` | `CGFloat` | UIKit/UICollectionViewCompositionalLayout.h |
| `UIWindowLevel` | `CGFloat` | UIKit/UIWindow.h |

The set is closed rather than taken one hop deep. Nothing in the SDK today
writes a typedef of a typedef of CGFloat, but nothing stops it either, and the
closure costs one pass.

## What the table got wrong

Thirteen entries, every one of them a four-byte value the bridge was reading as
eight. Nothing was added: no name in these headers contains the string
"CGFloat" while meaning a real double, so the substring test the new one keeps
underneath never produced a wrong exclusion.

| selector | the type | where |
|---|---|---|
| `setWindowLevel:` | `UIWindowLevel` | `UIWindow` |
| `windowLevel` | `UIWindowLevel` | `UIWindow` |
| `setDecelerationRate:` | `UIScrollViewDecelerationRate` | `UIScrollView`, and the compositional-layout twin |
| `decelerationRate` | `UIScrollViewDecelerationRate` | `UIScrollView`, and the compositional-layout twin |
| `systemFontOfSize:weight:` | `UIFontWeight` | `UIFont` |
| `systemFontOfSize:weight:width:` | `UIFontWeight`, `UIFontWidth` | `UIFont` |
| `monospacedSystemFontOfSize:weight:` | `UIFontWeight` | `UIFont` |
| `monospacedDigitSystemFontOfSize:weight:` | `UIFontWeight` | `UIFont` |
| `canDrawMapRect:zoomScale:` | `MKZoomScale` | `MKOverlayRenderer`, `MKOverlayView` |
| `drawMapRect:zoomScale:inContext:` | `MKZoomScale` | `MKOverlayRenderer`, `MKOverlayView` |
| `setNeedsDisplayInMapRect:zoomScale:` | `MKZoomScale` | `MKOverlayRenderer`, `MKOverlayView` |
| `applyFillPropertiesToContext:atZoomScale:` | `MKZoomScale` | `MKOverlayPathRenderer`, `MKOverlayPathView` |
| `applyStrokePropertiesToContext:atZoomScale:` | `MKZoomScale` | `MKOverlayPathRenderer`, `MKOverlayPathView` |

`UIFontWeight` is worth reading twice: `+systemFontOfSize:weight:` takes a plain
`CGFloat` for the size and a `UIFontWeight` for the weight. The old test threw
out the size and kept the weight, and the selector was listed because of the
argument that was *least* likely to be a double.

A removal is worth as much scrutiny as the wrong addition it is fixing: a
genuine double read as four bytes leaves the guest exactly as broken, one
register out of place in the other direction. What was checked is stronger than
the name — for each of the thirteen, *every* declaration in the SDK that spells
a `double`-canonical type under that selector was listed, and every one of them
resolves to CGFloat. A selector stays on the list the moment one declaration of
it anywhere takes a real double, which is why `duration` and `currentTime`, and
the rest of the times, are untouched.

The counts: 434 selectors take a real double becomes 423, and 213 return one
becomes 211.

## What did not change, and why

**The struct scan** had the identical `"CGFloat" in written` test and is fixed
the same way, but its answer is unchanged: the ten structs it names
(`CGPoint`, `CGSize`, `CGVector`, `CGAffineTransform`,
`CGAffineTransformComponents`, `CATransform3D`, `UIEdgeInsets`, `UIOffset`,
`NSDirectionalEdgeInsets`, `AVCaptionDimension`) spell every one of their
fields `CGFloat` outright. No struct in these headers has a field written
through one of the seven other names, and none mixes CGFloat with a real double
— which is still reported as a failure if it ever happens, because a name is
all `flattenStruct` has to go on.

**The `long long` lists** are unchanged, and the test that produces them does
not have this blind spot. It compares the *canonical* type exactly, so every
hop is already accounted for: `AVAudioFramePosition` is `int64_t` is
`long long` and is caught; `UIFocusGroupPriority` is `NSInteger` is `long` and
is not. Written spellings that reach the bridge through these headers are

| canonical | written as |
|---|---|
| `long long` | `long long`, `int64_t`, `AVAudioFramePosition` |
| `unsigned long long` | `unsigned long long`, `uint64_t`, `UInt64`, `AUParameterAddress`, `MPMediaEntityPersistentID`, `MTLGPUAddress`, `NSTextCheckingTypes`, `UIAccessibilityTraits` |
| `long` | `long`, `ptrdiff_t`, `NSInteger`, `BADownloaderPriority`, `GCKeyCode`, `NSDeviceCertification`, `NSProcessPerformanceProfile`, `UIFocusGroupPriority`, `UITextDirection` |
| `unsigned long` | `unsigned long`, `size_t`, `NSUInteger`, `AVAudioNodeBus`, `NSPropertyListWriteOptions`, `NSStringEncoding`, `NSURLBookmarkFileCreationOptions`, `UIBackgroundTaskIdentifier` |

and every one of them is the width the canonical spelling says it is, in the
guest as well as here.

There is one shape the canonical test could not answer: a type that is `long`
on a 64-bit host and `long long` in a 32-bit guest. The SDK has exactly two,
`intmax_t` and `uintmax_t`, and no Objective-C method in these headers is
declared with either. The generator now checks that on every run and says so on
stderr if it ever stops being true, rather than quietly halving a value.

## Redoing it

```
tools/generate_double_selectors.py -o core/include/ios32/double_selectors.h
```

It prints the CGFloat name set to stderr before the counts, so a new typedef
that joins it is visible without diffing the table:

```
8 names are CGFloat: CGFloat, CGPDFReal, MKZoomScale, ...
423 selectors take a real double, 211 return one; 83 take a real long long, ...
```

The `d`/`q` ambiguity itself is described at the top of the script;
`selectorTakesRealDouble` in `core/src/bridge/objc_bridge.mm` is where the answer is
used, and keeps a short hand-written supplement for frameworks the generator
does not parse.
