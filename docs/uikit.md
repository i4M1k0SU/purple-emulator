# UIKit, touches and views

An app of 2010 is driven by today's UIKit, and in places the two disagree
about what an app may expect. These are sixteen of the places, each found
through a report of an app that did not work or a measurement on a device
of the era.

## An index the app left on its stack

A guest that switches screens through an animation of its own can walk the
parent's subviews for the outgoing view's index and insert the incoming one
there:

    if (old == nil)                     idx = 0;
    else if ([old superview] != parent) /* falls through, idx unwritten */;
    else { for (idx = 0; subs[idx] != old; ++idx); [old removeFromSuperview]; }

    if (new && new.superview == nil) [parent insertSubview:new atIndex:idx];

The middle path never writes `idx`, so the send reads whatever that stack slot
held. It is the app's own bug and it shipped, because on the hardware it
shipped on the slot held something small.

Here it holds whatever this interpreter last left there. Where the middle
path meets a slot whose leftover is negative -- -1279541970 -- UIKit refuses
the insert outright. A guest whose insert was refused ran its update and
draw every frame at sixty frames a second and drew its background at 0,0,
into a view that was in no window: it could be neither seen nor touched, and
a tap in the middle of it landed on a bare UIView. That is the whole of the
"black screen" it was reported as, and `IOS32_VIEWDUMP` is what said so. A
guest that takes the same path and gets 1073760864 has it clamped by UIKit,
and works.

So the index is clamped rather than the app's stack guessed at: an in-range
index is untouched, and an out-of-range one lands where the era's own tolerance
put it instead of losing the view.

## A move that moved nothing

A modern `UITouch` carries force, contact radius and tilt as well as a
position, and iOS delivers `-touchesMoved:` when any of them changes. A finger
resting on the glass therefore produces a stream of moves at exactly the
position it was already at. The hardware these apps were built for reported a
move when the touch moved and at no other time, so a move that moved nothing is
not passed on.

A guest that reads its touches as edges is what the difference costs, and it
took three attempts to see because every reading of it was made at the wrong
precision or against the wrong point.

Such a guest records a press and a move as two states of one touch, in
methods of its own, turns the record into an edge once a frame -- `pressed =
~was & is` -- and reads the edge once a frame. On the phone its pause button
answered about one tap in four; on the simulator every tap, because a
synthesised touch has no force to wobble. `IOS32_SELWATCH` put the two side by
side: five taps where `-touchesMoved:` arrived with no frame at all between it
and `-touchesBegan:`, so the move overwrote the press before the guest could
see it, and all five did nothing; one tap with no move, three frames, which
worked.

The moved point is not near the pressed point. It is the same number: 0x4184ea1c
and 0x416cc9f1 in r2:r3 for both, which is what the guest reads. It is *not* the
same number on this side -- a `CGPoint` here is two doubles, a `CGFloat` over
there is a float, and the two deliveries differ by about a hundred-thousandth of
a point until the bridge narrows them. Two versions of this compensation
suppressed nothing at all before that was noticed: the first compared against
`-previousLocationInView:`, which is a different point again because iOS revises
a touch's estimated properties between deliveries, and the second compared the
host's doubles.

So the comparison is against the position the guest was last handed, narrowed to
the guest's own float. Only an exactly stationary touch is dropped, and the
recorded position is left alone when it is, so the drift of many suppressed
deliveries adds up to a real move rather than being thrown away one at a time.
A drag of any length still arrives: on the run that confirmed this, sixty-five
deliveries were suppressed and one thousand six hundred and thirty-four were
passed on.

## A selection that follows a scroll

A guest's license panel can be a `UIAlertController` with a long message,
which UIKit lays out in a text view. Closing it and then dragging anything --
the panel's own text, or a list one screen later -- took the whole host down
inside UIKit, in code the guest never called.

A text view today builds itself a private `_UITextInteractionEditMenuAssistant`,
and the assistant registers for `UITextSelectionWillScroll` and
`UITextSelectionDidScroll` so that an open edit menu slides along with the text
under it. It keeps the `_UITextLayoutCanvasView` it was built over without
retaining it. That canvas is UIKit's own view, not the guest's, and UIKit throws
one away and makes another whenever it lays the text out again -- without
telling the assistant, which outlives several of them. Both names are posted by
`-[UIScrollView _scrollViewWillBeginDragging]` for *any* scroll view in the
process, so the next drag anywhere reaches the assistant and
`-[UIView _containsView:]` walks a freed layer.

Finding it needed both halves: `NSZombieEnabled` named the address that was
messaged and nothing else, and a swizzle on `-[CALayer dealloc]` recorded which
view each layer had belonged to at the moment it was freed. The two matched at
`0x158417e10`, `_UITextLayoutCanvasView`.

Six shapes were measured before this one and none held. Refusing the
interaction in `-addInteraction:` never ran -- UIKit installs it by a private
route. Holding the canvas from `-didMoveToWindow`, from `-didMoveToSuperview`,
from both, holding the view the assistant named when it registered, and holding
every era text view for the life of the session each kept one canvas alive and
left a later one to die.

The same family takes the host down a second way, as one report had it: a
game running, the phone locked or the app put away, and the host aborts.
`-[UIApplication _applicationDidEnterBackground]` posts, a
`UITextSelectionDisplayInteraction` answers, and `-[UITextField
_selectionClipRect]` asks a freed field for its bounds -- by then a guest's own
array holding one `CTFeatureSetting`, which is what the unrecognized selector
names. `IOS32_SELECTIONWATCH` says that interaction registers for eleven names:
the dictation family, the viewport layout, an accessibility setting, and the
application lifecycle pair. The nine that happen while a field is being typed
into are left alone, so a field that really is editable keeps its caret where it
belongs; only the pair that fires on a transition -- the one moment the helper
touches every field the process ever had, whether or not it is still there -- is
refused.

So the registration is refused instead, which is the one moment the assistant
can be reached at all. It costs nothing that can be seen: what it does on those
two names is reposition an edit menu, and a text view of this era is never
editable and has no selection to put one over. It is refused for the whole
process rather than for guest views alone, because the assistant does not say
whose canvas it is holding -- and a launcher menu that fails to slide with a
scroll is a smaller thing than the launcher dying.

The text view that stands in for the era's (`Ios32TextView`,
`core/src/bridge/objc_bridge/standins_small_views.mm`) kept every one that
could not be edited until the session ended -- the last of the six shapes
above, which did not stop the crash. A guest's own subclass of UITextView is
a subclass of the stand-in, so its instances lived for the session whoever
let go of them, and their `-dealloc` ran only as the session ended. Nothing
else needs the hold: the registration is refused, and the stand-in takes its
interactions off. UIKit frees a text view when its superview and its owners
let go of it (measured on Mac Catalyst), and the stand-in's table names them
weakly now, so that the session's end still takes the live ones off the
screen (`Ios32RetireTextViews`). A guest's subclass is now taken apart in
the session, by the bridge, which runs neither UIKit's `-dealloc` nor the
stand-in's, so what the stand-in's `-dealloc` gives back -- the pan it drags
itself with, whose target is the view -- is given back from the bridge's
teardown of a guest's view (`takeApartAStandInsOwn`, which calls the
stand-in's own `-ios32LetGoOfItsOwn`), and the table's weak reference is
cleared by the runtime as the instance is destructed. The alert, the action
sheet, the popover, the film's player and its controller, the banner, the
search display, the web view and Game Center's screen have one each and are
taken apart the same way: a guest's subclass of the web view that went kept
its engine, and the page in it, running (`fw.subclass.*` in
`tools/devprobe/cases/fw_subclass_ends.m`). The table is written
and read in pools of the stand-in's own (`-ios32SettleSelection`,
`Ios32RetireTextViews`), as every weak table a guest reaches is
([bridge.md](bridge.md#a-weak-table-is-read-in-a-pool-of-its-own)):
finding a place for a view, a weak table reads the views it already names
whose hashes land where it looks, and all of them as it grows, and each read
is a retain and an autorelease, which in the guest's pool held another text
view past its owners and its superview -- until the guest drained the pool,
and for good in one it never drains.
`check_an_eras_text_view_is_freed_with_its_owners` runs the stand-in, cut
from the bridge, beside UIKit's own, names one beside another of a class
whose instances all hash alike, and takes a subclass of it apart as the
bridge does.

## A view out of a nib, brought to the screen

UIKit up to iOS 9 set the view a controller loaded from its own nib to the
controller's default frame as it loaded it: the application frame -- the
screen less the status bar where one was shown -- or the whole screen for a
controller that wanted full-screen layout. It did so where the controller's
`autoresizesArchivedViewToFullSize` was on, which is Interface Builder's
"Resize View From NIB"; a container sized its children itself.

Measured on an iPhone 5 on iOS 9 with an app started in landscape and linked
against the SDKs from 3.1 to 9.0
(`tools/devprobe/cases/fw_nib_view.m`), in `-awakeFromNib` of a controller in
the main nib:

| the nib's view | before 8.0 | 8.0 and after | of a controller made in code |
|---|---|---|---|
| 768x1004, flexible both ways | 320x568 | 568x320 | 768x1004 |
| 320x460, flexible both ways | 320x568 | 568x320 | 320x460 |
| 480x320, flexible both ways | 320x568 | 568x320 | 480x320 |
| 1136x640, both sides fixed | 320x568 | 568x320 | 1136x640 |

Neither the size nor the autoresizing mask is asked, and the frame is that of
the screen the app is told, which for an app built before iOS 8 is upright
until a window turns the view. Nor does it matter how the controller comes by
its nib: one whose archive names none and whose class answers `-nibName`, and
one whose own `-loadView` calls super, are given the same frame, and one made
in code whose own `-loadView` calls super keeps the nib's. With the status bar
shown it was 300x568 for an app built against 6.1, whose bar is along the long
side, and the whole screen for one built against 7.0. A controller made by
`-initWithNibName:bundle:` has the flag off.

Today's UIKit keeps the flag and the method that applies it: measured on Mac
Catalyst's UIKit, a keyed archive of a controller writes
`UIAutoresizesArchivedViewToFullSize` only when the flag is off, an archive
without the key decodes with it on, and `-autoresizeArchivedView` with the
flag on sets the view's frame, origin and all, to
`-_defaultInitialViewFrame` whatever the view's size or autoresizing mask.
But the launcher reads a guest controller's nib itself (`guestLoadView`),
so that method never runs, and the frame it would apply is the host's
screen, not the guest's.

No header has the flag, so the controller is not asked it. What its
archive says is read as UIKit decodes it (`noteTheArchivedResize`, from
UIViewController's `-initWithCoder:`), through NSCoder's own
`-containsValueForKey:` and `-decodeBoolForKey:`, and `archivedViewResizes`
answers that: on unless the archive holds the key as no, and off for a
controller made in code, which is what today's UIKit answers for one made
with `-init` or `-initWithNibName:bundle:`. A guest controller with a method
of its own for the flag is asked that.
`check_a_controllers_archive_says_whether_its_view_is_resized` decodes
controllers from keyed archives and NIBArchive nibs on Mac Catalyst's UIKit
and compares the rule with the flag UIKit keeps.

A controller archived together with its view, in the nib a library reads with
`-loadNibNamed:owner:options:`, is no other matter
(`tools/devprobe/cases/fw_nib_inline.m`): on the iPhone 5 a view of 480x320 or
of 320x460, whatever its mask, has the application frame from `-initWithCoder:`
on, and one whose controller has the flag off the size it was drawn with. There
UIKit still does it itself, with the host's screen, and `fitControllerView`
gives the guest its own screen for that as it asks for the view.

So `fitArchivedViewToScreen` (`core/src/bridge/objc_bridge/call_guest.mm`)
does it, by the pure `archivedViewBar` and `archivedViewSize`: the screen the
guest is told, less the bar. Games take that shape at its word. One reads its
view in `-awakeFromNib`, makes its framebuffer of it and swaps the two sides,
knowing the view to be upright still; one with a single 768x1004 nib for both
families takes the longer side for its width; and one whose controller, made
in code, has a nib for the 4-inch phone drawn in pixels halves the view
itself, which only comes out right where the view is still 1136x640. The
origin stays at the corner rather than below the bar: the launcher's own bar
is above the guest's window. `IOS32_ARCHIVED_FRAME=0` (docs/debugging.md)
turns the rule off, and `m32run --archived-view` answers it for any size.

One answer of the iPhone 5's is not followed. It sets a part of a page to the
whole screen too: a view whose mask lets neither side follow and that is
smaller than the screen both ways. A game built for iOS 3.2 keeps the
controller of such a page, 638x328, in its main nib with the flag on, and lays
the page over a box of that size on an iPad by its centre alone. Made 768x1024
there, it lay 348 points too high and 65 too far left, and its "Close", outside
the box, got no touch: the game could not be gone on with, and it shipped so.
Such a view keeps its nib's size (`pinned` of `archivedViewSize`). A view as
wide as the screen is none of these, nor is a phone's whole page, upright or
on its side, on an iPad's screen; and the views known to need the frame let
both sides follow.

## A view made in code, given the application frame's size

A controller of iOS 3 to 9 with no nib had its view made at the default
frame too: `-[UIViewController loadView]` made a view the size of the
application frame, and `-[UITableViewController loadView]` made its table
at `[[UIScreen mainScreen] applicationFrame]`, both flexible both ways. A
guest could ask for `[self view]` straight after `-initWithStyle:`, size a
header from its width, and add the table to a view of its own with no frame
or mask of its own, and its list was there.

Today's UIKit, measured on Mac Catalyst outside any window and before any
container sizes it, makes a plain controller's view, a collection view
controller's, and a navigation or tab bar controller's own the size of the
screen -- which `fitControllerView` brings to the guest's -- but a table
view controller's table at 0,0 0x0, mask 18, plain or grouped, for its
container to size. Added to a view that never sizes it, a table that size
asks its data source for its sections and rows and never for a cell, and
the list is empty. Pushed on a navigation controller, the same table is
sized as the push is laid out, and nothing is missing.

So `fitMadeViewToScreen` (`core/src/bridge/objc_bridge/call_guest.mm`),
which `guestLoadView` calls after UIKit's own `-loadView` where no nib of
the guest's gave the controller its view, gives a view that came out with
a side of nought the size of the era's application frame: the screen the
guest draws into (the surface, `screenOverride`), less twenty points off
its height where the guest shows a status bar now and the controller does
not want full-screen layout, decided through the helpers a nib's view is
(`controllerSays`, `aContainerSizesTheView`, `applicationFrameBar`); the
pure halves of this rule are `madeViewGrowth` and `madeViewSize`. The view is
put at the corner, 0,0, as a nib's is, and not at the
0,20 the era put it below a bar: the launcher's own bar is above the
guest's window. Its autoresizing mask is its own.

That is not `-applicationFrame` as the guest is answered it, which is
`screenBoundsOverride` with no bar taken off, and upright for a guest built
before iOS 8 that is handed a landscape surface. Such a guest's view gets
the surface's size -- 1024x748 for an iPad on its side, not turned upright
-- on purpose: `fitControllerView` gives every view UIKit made the surface
(but a plain `UIViewController`'s in a guest built before iOS 6 whose
screen answers upright), and a table the upright size in a landscape surface
would hang off its bottom edge.

A guest of the era made the framework's own class as often as a subclass
of its own: `[[UITableViewController alloc] initWithStyle:...]`, asked for
its view, or its table, before any window. And a subclass of its own often
had a `-loadView` that was `[super loadView]` and a few lines after it.
Measured on an iPhone of iOS 9 (`tools/devprobe`,
`UITableViewController.initWithStyle:plain.view.frame` and
`UITableViewController.subclassWithItsOwnLoadView.initWithStyle:plain.view.frame`),
with the app linked against every SDK from 3.1 to 9.0, both views were 0,20
320x548, flexible both ways; here both were 0,0 0x0, since `guestLoadView`
is put only on the guest's own classes that have no `-loadView` of their
own. So `-[UITableViewController loadView]` is followed, process-wide, by
the same fit (`installFrameworkLoadViewFit`, put on by `bindClasses`, and
`fitAFrameworkControllersMadeView` in `call_guest.mm`) for a controller of
the guest's: one the live session's handle table names -- which is how the
guest came to have it -- or one of a class of the guest's own, which comes
there through `guestLoadView` or through its own `-loadView`'s
`[super loadView]`. The size is the one above, at the corner. The launcher's
own controllers are not the guest's and are left as UIKit makes them, and a
plain `UIViewController`'s or a collection view controller's view, which
today's `-loadView` makes the screen's size -- for a subclass's
`[super loadView]` as for the framework's class -- is `fitControllerView`'s
at the `-view` that asked for it: the device's 0,0 320x568 for the plain one
in an app linked against 9.0.

The fit is made inside UIKit's `-loadView`, as it returns, so it sees the
table that `-loadView` made and nothing the guest did after. A guest
`-loadView` that goes on to size the table, to put it back to 0x0 or to put
a view of its own in its place has the last word, as it had on the device,
and one that makes its own view and never calls super never reaches the
fit: a view the guest made itself is its own however small. A class that
goes through `guestLoadView` is fitted there first, and the fit
`guestLoadView` makes after UIKit's `-loadView` returns then finds a view
with a size and does nothing.

A view UIKit sized is left alone and its controller asked nothing; a nib's
view is the archived rule's; the view of a controller with a parent, or of
a popover's content, is its container's to size, and the guest's own
`-wantsFullScreenLayout` is not asked for it. A table given the size
before it is pushed is still sized by the navigation controller it is
pushed on. Without a screen the guest is told (`IOS32_SCREEN=off`) nothing
is done. `IOS32_LOADVIEW_FRAME=0` (docs/debugging.md) leaves every such
view as UIKit made it, and `m32run --made-view` answers the rule for any
size.
`check_uikit_makes_a_table_controllers_view_with_no_size_and_the_fit_gives_it_the_frame`
measures UIKit's half on Mac Catalyst and runs the fit, cut from the
bridge, on UIKit's own views, and
`check_a_framework_table_controller_the_guest_made_is_given_the_frame` puts
the hook on and asks the framework's class, and classes made at run time
whose `-loadView` calls super or makes a view of its own, for their views
and their tables.

## A controller's nib is in the guest's bundle

UIKit's `-loadView` reads the nib the controller names, or else the one of its
class's name, out of the bundle the controller was made with, and where it has
none out of the main bundle, which in this process is the launcher's. A guest's
`-initWithNibName:bundle:` is handed the guest's bundle for a nil one; a
controller that a nib decoded never went through that. So `guestLoadView`, which
the bridge puts on the guest's controllers that have no `-loadView` of their
own, reads the nib from the guest's bundle itself (`loadTheGuestsNib`). A class
that has its own and calls super reaches UIKit's, which is preceded, process-wide
and for the guest's classes alone, by the same look
(`installGuestNibsUnderTheirOwnLoadView`): a game's about page that came out of
its main nib and answers `-nibName` itself raised there and never opened. One that
has the guest's bundle, as a controller gets it whose nib the archive names, is
read so too: UIKit finds it, and lays the host's screen's frame on it, without the
guest's status bar taken off. One made with another bundle, and a storyboard's, are
left to UIKit. `IOS32_NIBWATCH=1` says which nib each one asked for.

A controller made without a nib's name, by `-init` or with nil for it, tells the
name all the same where there is a nib of its class's name, or of that name
without "Controller": on the device `-nibName` answers it before the view is read
and after (`tools/devprobe`, `fw.nibnamed.*`, the same linked against 2.0, 3.1, 4.3
and 9.0). Today's UIKit looks in the launcher's bundle and answers nil, so the
guest is told by the same look the nib is read by (`nibNameTheGuestIsTold`). A
class with a `-nibName` of its own is asked that, and is told nil where that calls
super.

## A dialogue the app takes down

UIAlertView and UIActionSheet told their delegate
`-alertView:clickedButtonAtIndex:` (`-actionSheet:clickedButtonAtIndex:`)
for a button a person pressed, and only then. A dismissal the app asked for
with `-dismissWithClickedButtonIndex:animated:` told the delegate that the
dialogue will go, before it began to, and that it went, once it had, with
the app's index -- and of no click. Measured on an iPhone of iOS 9
(`tools/devprobe`, the `ownership.UIAlertView.delegate.*` cases) with the
same app linked against the SDKs of 3.1, 4.3, 6.1 and 9.0: `willDismiss:0`,
`didDismiss:0`, for every one. The stand-ins sent the click first, as if the
guest's index had been pressed, so a delegate that acts on the button in its
click -- the common case -- acted on a button nobody pressed. They tell the
two now (`-dismissWithClickedButtonIndex:animated:` and `-ios32Dismissed:`
in `core/src/bridge/objc_bridge/standins_alerts_popovers.mm`): the first
before the controller is dismissed, the second from its completion, and a
press, a second dismissal or a quiet one (the alert's private `-dismiss`) in
between is nothing.

A sheet closed as a popover is, by a tap outside it, is the one way down
that is neither a press nor the guest's. On the iPad of the era a sheet was
a popover with no cancel button drawn, and a tap outside it was that
button's press: the delegate heard the click with the cancel index -- -1
for a sheet given no cancel button -- and then that the sheet will go and
went. `-actionSheetCancel:` is the system cancelling a sheet (the Home
button, in UIActionSheet.h's words), heard in place of the click by a
delegate that answers it; the launcher never cancels a sheet that way, and
the stand-in, which sent it beside the click, sends the click alone. That
is read from the era's documentation and what its apps were written
against, not measured: the iPhone at hand shows no sheet as a popover.

Game Center's two screens and the media picker follow the same rule. Their
delegate heard `-leaderboardViewControllerDidFinish:` (the achievements',
`-mediaPickerDidCancel:`) from the screen's own Done or Cancel, and took the
screen down there; one the app dismissed itself was told nothing. The
stand-ins' notice button is that Done, and it still tells the delegate; but
the stand-in also told it when the guest dismissed the screen itself, and a
delegate that dismisses the screen in that callback dismissed whatever its
controller presented by then instead. It tells nothing now
(`-viewDidDisappear:` in `standins_capture_gamecenter_share.mm`), and takes
down the notice if it was still up, without a word. A screen whose view only
moves within its window has not been dismissed: a guest may hang a picker's
view on a window with no root controller, which the launcher then makes that
window's root, and UIKit says it disappeared once it is back.
`check_a_dismissal_the_guest_asks_for_is_not_a_click` runs the stand-ins,
cut from the bridge, on Mac Catalyst's UIKit.

A dialogue is up before anything of its end is heard. On the iPhone of iOS
9 the delegate heard `-willPresentAlertView:`, `-didPresentAlertView:`, and
only then the dismissal a guest sent a second later, by when the
presentation's animation had long ended. The stand-ins tell the second from
the presentation's completion, and a presentation here can take longer than
the second -- the first alert of a session, a host busy with the launch --
so a devprobe run on the simulator once heard willDismiss, didPresent,
didDismiss: a delegate that starts something in `-didPresentAlertView:` and
stops it in the dismissal's callbacks started it after it had stopped it.
Whatever ends an alert or a sheet -- a press, the guest's dismissal, the
alert's quiet `-dismiss` -- now tells `-didPresent...` first where the
presentation has not (`-ios32SayPresented` in `standins_alerts_popovers.mm`),
and the presentation's own end then says nothing more; a sheet nothing could
present was never up and hears no such thing.
`check_a_dialogue_is_up_before_it_ends` holds the presentation's completion
back and ends the dialogue each way meanwhile.

## A dialogue with the app's own views in it

UIAlertView and UIActionSheet were views, and apps put views of their own in
them: a text field over the empty lines of a message, a spinner in an alert
with no button, a picker over a sheet's title of a dozen empty lines, a panel
a subclass draws. A UIAlertController shows none of it, so an app that asked
for a name got a dialogue with nothing to type in.

In an app built before iOS 7 such a dialogue goes up itself
(`core/src/bridge/objc_bridge/era_dialogues.mm`): laid out as the systems of
the time laid it out, in a controller presented from the dialogue window like
every other. It does where a view of the app's is in it as it is shown, or is
put in later; where its title or message ends in two empty lines, or it has no
button at all; and where its class is the app's and has a `-layoutSubviews` or
a `-drawRect:` of its own. Every other dialogue is a UIAlertController, as
before.

It has its size before the delegate is told that it will be shown, so an app
can place its views by `-bounds` and grow it with `-setFrame:` there or after
`-show`. An alert lies in the middle of what the keyboard leaves free, wherever
the app moved it: before iOS 4 the app had to move it itself. A sheet lies at
the bottom, as wide as the guest's screen, or 320 points for an iPad's. A press
tells the delegate first and the targets the app added to the button after.

The era's numbers are the ones its apps count on -- 284 points wide, a field at
12, 45 under a one-line title, the room of a row of buttons under an alert
that has none, for a spinner 50 points above the bottom -- and are not
measured; no device of that age is
at hand. An iPhone 5 of iOS 9 leaves an app's own views out of its alerts,
whichever SDK the app was built against, and that is not followed.

## A dialogue's delegate

UIAlertView and UIActionSheet did not retain their delegate, and nor did
GameKit's leaderboard and achievement screens, MPMediaPickerController or
UIPopoverController: `assign` in the SDKs of the era and `weak` in today's
headers (UIPopoverController's has not changed since the class was
deprecated in iOS 9). What they kept was a weak reference that goes to
nil. Measured on an iPhone of iOS 9 (`tools/devprobe`,
`ownership.UIAlertView.delegate.*`) with the same app linked against the
SDKs of 3.1, 4.3, 6.1 and 9.0: a UIAlertView's delegate whose owner let go
of it -- while the alert was up, or after it had gone -- was freed at that
release, `-delegate` read nil from then on, and a dismissal sent
afterwards told nobody. Measured on Mac Catalyst's UIKit, the runtime's
attributes for each of those properties say weak, and a delegate given to
their initialisers or setters keeps its count, is freed when its other
owner lets go, and reads back as nil. A guest of the era is written
against that. The object that raises an alert is usually its delegate: it
makes the alert with `delegate:self`, sends it `-show` and `-release`, and
is let go of in turn by whatever owns it, and its `-dealloc` is where it
stops what it was doing.

The bridge stands in for all of these -- `Ios32AlertView`,
`Ios32ActionSheet`, `Ios32GameCenterViewController`,
`Ios32MediaPickerController` and `Ios32PopoverController`
(`core/src/bridge/objc_bridge/standins_*.mm`). The first four once
retained their delegate until they went; but a stand-in handed to the
guest was kept for the session by the handle table, which holds one for a
turn now ([bridge.md](bridge.md#what-is-held-of-a-guests-object)), so every
delegate a dialogue was ever given lived for the session too. A scene that put up an alert when a request failed was never freed
when the next screen replaced it, and the music its `-dealloc` would have
stopped went on under the next screen's. They were then made to hold the
delegate only while the dialogue was up, from its show until the delegate
had been told it went (2026-12-15): which freed the scene, but still kept
alive a delegate its owner let go of while the dialogue was up, which went
on hearing every callback and was read back from `-delegate`, where the
device had freed it at once and told it nothing.

So a stand-in names its delegate as UIKit did, by a weak reference of the
runtime's (`Ios32NameDelegate` in `standins_alerts_popovers.mm`, through
`objc_storeWeakOrNil`, which names nothing where the object is being
deallocated rather than end the process), and retains it only around each
callback, read again each time (`Ios32DelegateRetained`,
`Ios32TellModalDelegate`), as UIKit's own loads of a weak delegate did.
`-delegate` answers it autoreleased, or nil once it has gone
(`Ios32DelegateNow`). A delegate its owner let go of while the dialogue
was up is freed then and told nothing more; one let go of from inside a
callback of its own -- its click, say -- goes as that callback returns,
and hears neither the will-dismiss nor the did-dismiss after it. A guest's
object is a weak reference's like any other: its `-dealloc` is NSObject's
in the end, which clears the reference. A session's instances, though, are
taken apart rather than freed at its end, and the next session is given
their memory, so a dialogue still up then -- each joins the list
`Ios32DismissAlerts` walks as it goes up -- forgets its delegate before
anything else is done (`Ios32ForgetDelegate`), and a callback that comes
late reads nil rather than that memory.

An alert answers a dismissal once, for the controller that is up: a second
`-dismissWithClickedButtonIndex:animated:` sent before the first is done,
or a press while one is under way, tells the delegate nothing more. The
alert's private `-dismiss` tells the delegate nothing, and puts the alert
away as a press does once it is down: the alert is not visible, and a
dismissal sent afterwards -- from the delegate's own `-dealloc`, say --
finds nothing to dismiss.

`IOS32_DIALOGUE_KEEPS_DELEGATE=1` (docs/debugging.md) has the alert, the
sheet, Game Center's screen and the picker retain their delegate as well,
for life, as they did before either change; the popover, which never did,
is not under it.
`check_a_dialogue_names_its_delegate_weakly`,
`check_game_center_names_its_delegate_weakly`,
`check_a_popover_names_its_delegate_weakly` and
`check_the_dialogue_delegate_switch_keeps_it_as_before` run the stand-ins,
cut from the bridge, on Mac Catalyst's UIKit with and without the switch.

## What an iPhone of iOS 9 says of itself

A guest built before iOS 10 is told it runs on iOS 9.3.5
(`ObjCBridge::eraSystemVersion`), and an iPhone 5 of iOS 9.0.2 is the device
at hand to measure against (`tools/devprobe`, the `fw.device.*`,
`fw.fonts.*` and `ownership.UIPopoverController.*` cases). Four answers
followed the host where that device says otherwise.

- **The system's name.** `-[UIDevice systemName]` was "iPhone OS" on every
  system before iOS 10, on an iPad as on a phone, and the host says "iOS".
  It is answered "iPhone OS" beside a version before 10
  (`systemNameIsTheEras`, asked in msgSend next to `-uniqueIdentifier`), so
  that the name and the number are one system's; a guest told the host's own
  version hears the host's own name.
- **The screen in pixels.** `-[UIScreen nativeBounds]` (iOS 8) went to the
  host, 1206x2622 in the simulator beside the 320x568 the guest is told. It
  is the told screen at the told scale now, upright whichever way the
  interface is turned: 640x1136, as the device says.
- **A font's leading and line height.** The bridge answered `-[UIFont
  leading]` with Core Text's line height for every guest, and `-lineHeight`
  as the host does. The device answers the two by the SDK the app was linked
  against, in three tiers, measured with the same app linked against 3.1,
  6.1, 7.1 and 9.0:

  | Helvetica at 12 points | 3.1, 6.1 | 7.1 | 9.0 |
  | --- | --- | --- | --- |
  | `-lineHeight` | 15 | 13.8 | 13.8 |
  | `-leading` | 15 | 13.8 | 0 |

  Before iOS 7 both are the line height of iPhone OS 2 to 6: the font's
  ascender, descender and line gap each rounded up to a whole point on its
  own (`eraFontLineHeight`) -- 15 for Arial at 12, whose gap is 0.39; 19
  for Hiragino at 12, whose gap is 6 -- what `-leading` meant before
  `-lineHeight` came in iOS 4, and what a guest of that age steps its lines
  by. From 7.0 `-lineHeight` is Core Text's, as the host's is, and
  `-leading` the same number. From 9.0 `-leading` is the font's own gap -- 0
  for Helvetica and the system font, 0.39 for Arial at 12 -- and the host,
  measured on Mac Catalyst, answers the same. `fontLineAnswerFor` picks the
  tier. Its two lines are inferred between the SDKs measured either side:
  7.0 between 6.1 and 7.1, where UIFont became a Core Text font, and 9.0
  between 7.1 and 9.0, no 8.x having been measured. Three fonts had parts of
  their own then, which `eraFont` gives and `-ascender` and `-descender` of a
  guest of that age answer: Helvetica, whose ascender had 0.15 of its size
  added in whole points; the system's, whose face was Helvetica Neue UI and
  whose parts were Helvetica's; and Courier. With them the height is the
  device's for every font measured, Helvetica and the system's at every size
  from 8 to 40.
- **A text's size.** Before iOS 7 a text was answered as whole points across
  and its lines down, each line the ascender and the descender rounded up on
  their own, without the gap (`eraTextLine`). Today's UIKit answers
  `-sizeWithFont:constrainedToSize:` and a label's size in fractions. A guest
  that kept whole numbers of them gave a title the 181 of its 181.26 points,
  and its end was drawn as dots. The device answers as follows (Helvetica at
  17, the same text; `fw_fonts.m`):

  | | 4.3, 6.1 | 7.0 | 8.0 |
  | --- | --- | --- | --- |
  | `-sizeWithFont:constrainedToSize:`, 100 across | 92x84 | 91.67x78.2 | 91.67x78.2 |
  | `-[UILabel sizeThatFits:]`, one line | 337x21 | 337x20 | 336.5x20 |

  `era_text_sizes.mm` answers the twelve forms of `-sizeWithFont:` and
  `-drawAtPoint:`/`-drawInRect:` with a font, and a label's `-sizeThatFits:`
  and `-textRectForBounds:limitedToNumberOfLines:`, as the first column for a
  guest linked before 7.0 and a label as the second before 8.0. A height given
  holds the lines whose ascender is in it, less the gap (`eraLinesWithin`): 39
  points hold two of Helvetica at 17, where today's hold one, so UIKit is given
  a height that holds as many. Only a label of the guest's is, not one UIKit
  makes for a bar or a button. What stays different: the lines are drawn
  today's distance apart, so a text of many ends a little above the size it is
  said to have; the system font's widths are those of today's face; and
  `-boundingRectWithSize:options:context:` of iOS 6's attributed strings is
  UIKit's.
- **A popover on a phone.** `-[UIPopoverController
  initWithContentViewController:]` raises NSInvalidArgumentException on an
  iPhone, "called when not running under UIUserInterfaceIdiomPad.", as every
  iPhone did since the class came in iOS 3.2. The stand-in
  (`Ios32PopoverController`), there so that an iPad-only guest on a phone
  gets its popover, made one for every guest. It raises now with UIKit's
  words where the guest is told it is not on an iPad (`guestIsPad`), and a
  guest told it is on one -- an iPad-only app anywhere, a universal one on an
  iPad -- is made its popover as before. A universal app of the era asks the
  idiom before it makes one, and one that tries the class and catches the
  raise takes the iPhone's way again; no app it was tried with makes one
  where it is told it is a phone.

The rest of what that device answers differently is the host's UIKit and
fonts themselves -- the system font's names and widths, the bars' and
controls' default sizes, the colours of iOS 7 -- and is left as the host
draws it: telling a guest the device's numbers would move every app's
layout away from what is drawn. Some of it the device also answers by link
SDK -- an app linked before iOS 7 is made labels with a white background and
switches 94 or 79 points wide, and a default cell's text 10 points in; one
linked before 9.0 is made tables with 44-point rows -- and that is left too. `check_the_system_name_and_a_fonts_leading_are_told_by_the_era`
and `check_a_screens_native_bounds_are_the_told_screens_pixels` run the
rules cut out of the bridge, and `check_a_popover_on_a_phone_raises_as_uikits_did`
runs the stand-in on Mac Catalyst's UIKit, told a phone and then an iPad.

### What today's UIKit does by default that iOS 9 did not

Some of the rest is not a size but a default only today's system has, or
the host's own display leaking into an answer about the screen the guest
is told. Those are given the guest the device's way, by hooks on UIKit's
classes put on once for the process from `bindClasses`
(`installEraUIKitDefaults` in `call_guest.mm`, beside
`installFrameworkLoadViewFit`), and two answers in msgSend.
`IOS32_ERA_UIKIT=0` puts none of the hooks on and hands the guest UIKit's
own fixed coordinate space.

A hook acts only on what is the guest's, which the thread says: an object
made inside a host call the guest made
(`ObjCBridge::insideAHostCallOfTheGuests`), or inside one of the places
this side makes the guest's things for it, which mark themselves
(`GuestMakes`): a guest controller's `-loadView` (`guestLoadView`), the main
nib and the main storyboard UIApplicationMain reads, a nib whose owner the
guest holds (`-[UINib instantiateWithOwner:options:]`, which covers UIKit's
own `-loadView` for a guest controller and a storyboard's scenes), and a
send of a guest thread's carried to the main thread. An object the guest
already holds (it has a handle) or of a class of the guest's own is the
guest's wherever it is asked from. The objects that are made are of
UIKit's class itself or of a guest class under it; UIKit's own private
subclasses -- the table inside a picker's wheels -- are UIKit's. The
launcher's own date pickers, tables, text views, bars and view
controllers are not the guest's and are as UIKit makes them.

- **A date picker is the wheels.** The device made every UIDatePicker the
  wheels, 0,0 320x216 from `+new`, fitting 320x216 and of that intrinsic
  size, with the app linked against every SDK measured; today's default is
  the compact button, 172.67x40.33 with no intrinsic size. A guest's is
  given `preferredDatePickerStyle` Wheels as it is made (`-initWithFrame:`,
  `-initWithCoder:`); choosing the wheels makes a picker 320x216 whatever it
  was asked, so the size it was made at -- the frame asked for, or its
  nib's bounds and centre -- is given back, a side of nought being the
  wheels' 320 or 216.
- **An old app's wheels are on white.** For an app linked before iOS 7 the
  device draws a UIPickerView, and a date picker's wheels, opaque: a light
  drum in a frame of its own, with a clear `backgroundColor` as well
  (`tools/devprobe`, `fw.picker.*`: the same linked against 4.3 and 6.1, and
  clear against 7.0). Today's is always clear, and its black rows were lost
  on the dark panel of an action sheet. Such a picker of the guest's is given
  a white view below its wheels as it is made, the first of the parts it is
  told of ("The parts of a control"); the frame around it is not drawn, since
  the wheels are today's.
- **An old app's placeholder is a light grey.** For an app linked before iOS 7
  the device writes a text field's placeholder in white at 0.7, whatever the
  field lies on, and says so in `-attributedPlaceholder`; from 7.0 on it is
  nearly black, and thin, as today's is (`tools/devprobe`,
  `fw.placeholder.*`: the same linked against 2.0, 4.3 and 6.1, and the other
  against 7.0 and 9.0). So the hints in an old app's black fields were black on
  black. The placeholder a guest's field is given, by `-setPlaceholder:` or its
  nib, is written in the old grey, and one the app gave a colour of its own is
  left. The field inside a search bar is UIKit's, and keeps today's.
- **An old app's rounded button is white, and its picture as it is.**
  `UIButtonTypeRoundedRect` has been `UIButtonTypeSystem` since iOS 7: the
  same number, 1, and another button. For an app linked before 7.0 the device
  still draws the old one (`tools/devprobe`, `fw.button.*`: the same linked
  against 4.3 and 6.1, and the new one against 8.0): white with a thin grey
  edge, blue all over while it is held, its title dark blue in bold 15, and a
  picture it is given in its own colours. Today's draws every picture as a
  stencil in the tint's colour, so a game whose buttons are pictures had plain
  blue blocks. A guest's is made as a custom button, which leaves pictures
  alone, with the old colours and a layer below everything for the white
  (`era_buttons.mm`): where the guest sends `+buttonWithType:`, and where its
  nib says type 1. It answers 1 for its type. The white is there below a
  background picture as well, and shows where the picture is clear; one the
  nib makes as a class of the app's own has none.
  `-sizeThatFits:` is the device's as well: the content with 24 beside it and
  16 above and below, at least 44 high from 6.0 on, and for a custom button the
  content alone, to which today's adds twelve points of height. A nib that gives
  a title white for the ordinary state and no other colour reads as one that
  gives none, and an appearance proxy's title colour does not reach such a
  button.
- **A table read again gives each row its own cell.** On the device the cells in
  view as `-reloadData` is sent come back in the rows' order, each to the row
  that had it, as many rows as there are then; a reuse identifier has its own
  order (`fw.cellreuse.*`, the same linked against 3.1, 4.3 and 9.0). Today's
  UIKit gives them back in another order. An app can rest on the first: one
  whose rows take what they do not need out of the cell they are given, and put
  nothing back, showed a menu with every other row empty once a page of it had
  been left. The cells in view are noted as a guest's table is read again, and
  `-dequeueReusableCellWithIdentifier:` answers the one whose turn it is
  (`theCellWhoseTurnItIs`). UIKit keeps only so many for later and puts the rest
  out of the table: one of those is given too, and is sent `-prepareForReuse`
  as any other. Not covered: rows scrolled into view. The device gives them the
  cells that have just been scrolled off, and today's UIKit makes the new rows'
  first and lets go of the old ones after.
- **A table estimates nothing.** The device answered 0 for
  `-estimatedRowHeight`, and asked every row's height before it drew;
  today's UIKit answers -1, automatic, and estimates. A guest's table is
  given 0 for the row's, the header's and the footer's estimates as it is
  made (`-initWithFrame:style:`, `-initWithCoder:`); a value the guest sets
  afterwards, or its nib names, is its own. The row height is today's.
- **A text view's font once it has text.** The device answered nil for a new
  UITextView's font and Helvetica 12 once it had text; today's goes on
  answering nil. A text view the guest holds answers Helvetica 12 where
  UIKit says nil and it has text.
- **A bar put nowhere is measured on the told screen.** UISearchBar's and
  UITabBar's `-sizeThatFits:` take the width from the display where the
  bar has no superview, and a tab bar adds the bottom of the display's safe
  area: a search bar's `-sizeToFit` came out 402 across beside a told 320, a
  tab bar 402x83 (34 of it the simulator's home indicator), and a tab bar
  controller laid its bar out at 0,791 402x83 from that answer before it
  was shown. The device said 320, 320x49 and 0,519 320x49. Such a bar of
  the guest's is answered the told screen's width where UIKit answered the
  display's or the scene's, a tab bar less the display's bottom inset (the
  most any window of the host's scenes has there) where UIKit has counted it,
  which iOS 16 does not for a bar in no view, and the bar of a tab bar
  controller whose view `fitControllerView` brings to the told screen is
  moved to the view's new bottom (`tabBarInAFittedView`). The heights
  themselves -- today's 64-point search bar, the 49 of a tab bar -- are
  today's UIKit's, as the bars' sizes are; a bar in a view is UIKit's.
- **A guest's bars stay across the top and the bottom.** iOS 27.1 can put
  a window's bars -- the tab bar, and the navigation and tool bars' items
  beside it -- in a vertical bar down one edge of a device that has one
  (`UIVerticalBarEdge.h`), and the launcher, linked against that SDK, is
  opted in, so a guest's tab bar would be a strip down the side of a screen
  laid out for one along the bottom, and its navigation bar's buttons not
  where its screens put them. The SDK's way out is per controller:
  `-preferredVerticalBarBehavior` answering `UIVerticalBarBehaviorDisabled`,
  after which the bars fall back to the horizontal ones. By
  `UIViewController.h` it is asked of the window's root, or the nearest
  presentation, and on down through
  `-childViewControllerForPreferredVerticalBarBehavior` -- a navigation
  controller answers its top child, a tab bar controller its selected one --
  to the first controller that answers no child, whose behaviour it is. The
  root alone would do where the root is the guest's, but a chain may begin
  at a controller of UIKit's or reach one the guest never had a handle for;
  so every controller the guest holds -- a plain UIViewController, UIKit's
  containers, the guest's own classes -- answers Disabled and no child
  (`installGuestBarsAcrossTheTopAndBottom`, on UIViewController's two
  methods and on each of UIKit's containers that has its own), and a chain
  that reaches any of them stops there with Disabled. The launcher's own
  controllers are not the guest's and keep the vertical bar. The hook goes
  on only where UIKit has the two methods. UITabBarController's `-mode` is
  not touched: it resolves to the tab bar unless a tab is a UITabGroup,
  which no app of the era has, and the sidebar's `-preferredPlacement` is
  asked only in that mode. A tablet's tab bar at the top is the regular
  width's, and a guest's window is already given the phone's compact width
  (and an iPad guest's the regular). The SDK's headers name no Info.plist
  key for the vertical bar.
- **The proximity sensor reads back on.** The device read YES back after a
  guest set `proximityMonitoringEnabled`; a simulator has no sensor and
  read NO. What the guest sets is kept for its session and answered while
  it is told it is a phone; the setting still goes to UIKit.
- **The screen's fixed coordinate space.** `fixedCoordinateSpace.bounds`
  was the host's display, 0,0 402x874, where the device said 0,0 320x568.
  The guest is handed a stand-in (`Ios32FixedCoordinateSpace`, told by the
  name iOS 9 gave UIKit's, `_UIScreenFixedCoordinateSpace`) whose bounds are
  the told screen with the short side across, and which turns a point or a
  rectangle between itself and the screen, or a view measured in its window,
  a quarter round for the two landscapes and half round upside down.
  UIView's own conversions are hooked to ask it where it is the other space,
  because UIKit's do not ask a space they do not know; the screen asks it
  itself. The screen's `-coordinateSpace` is the screen, whose bounds were
  already the told screen's.
- **The application.** `-supportedInterfaceOrientationsForWindow:` answered
  the launcher's 30 where the device said 2, the app's own portrait. It is
  the guest delegate's `-application:supportedInterfaceOrientationsForWindow:`
  where it has one, else what the guest's plist names (read as every reader
  of the key reads it), else all on an iPad and all but upside down on a
  phone, as UIKit's header says. And the launcher's application, which
  `+sharedApplication` hands a guest that made none of its own, is a
  SwiftUI subclass with a mangled name; it is told by UIApplication's name
  (`guestVisibleClassName`), as the device said. Only the name:
  `-isMemberOfClass:` of UIApplication still says no.

`tests/checks/objc_standins.py` runs all of these on Mac Catalyst's UIKit,
cut from the bridge, under a session that says what is the guest's
(`_era_uikit_answers`; the vertical bar's two methods are stood in as the
header documents them where this Mac's UIKit is older than 27.1), and
reads the arms, the marks and `bindClasses`. None of it has been seen on a
simulator or a device: in particular, where the display's bottom inset
comes from for a windowless tab bar, and the vertical bar on a device that
has one.

### What is behind a table's cell

Today's UIKit gives a cell nobody coloured a white ground. An iPhone 5 on
iOS 9 answers by the SDK the app was linked with
(`tools/devprobe/cases/fw_cell_background.m`, built against 4.3, 6.1, 7.0 and
9.0):

- before iOS 7, a plain table's cell has the table's background colour,
  whatever colour the app gave the cell before it answered it, and takes the
  table's next colour as the table is given it. Only a colour set in
  `-tableView:willDisplayCell:forRowAtIndexPath:` or later is the cell's own.
  A table of no colour has cells of none;
- before iOS 7, a grouped table's cell is white until it is coloured, and
  shows nothing of its own round or through a `backgroundView` the app gives
  it: the colour was drawn by the group's rounded picture, which that view
  replaces;
- from iOS 7 on, a cell's colour is its own, white until it is coloured, and is
  seen through its `backgroundView`;
- for every SDK a `backgroundColor` of nil is no colour, where today it is the
  default one.

So an app that put a picture behind a clear table, drew its labels in white and
left the cells alone had white writing on white rows. `cell_grounds.mm` gives
each cell the colour the device's had, as the guest's data source answers it
and as the guest sets a table's or a cell's `backgroundColor` or
`backgroundView`, by UIKit's own setter and not by one of the guest's below it.
Not covered: the cells of a storyboard's static table, which no method of the
guest's answers. A chosen row is today's grey, where the device's was blue for
an app of before iOS 7.

### What is behind a table, and behind a tab bar controller's page

Measured by `tools/devprobe/cases/fw_table_ground.m` on the same iPhone, built
against 4.3, 5.0, 5.1, 6.1, 7.0 and 9.0:

- a tab bar controller's view has no `backgroundColor`, whichever SDK the app
  names, as no controller's own view has: behind a page the app left clear is
  what it put in its window. Today's UIKit gives it the system's white, and
  that colour is taken back as the view is made (`leaveTheTabsViewClear` in
  `call_guest.mm`);
- before iOS 7 a grouped table's stripes were its `backgroundView`'s, over a
  clear `backgroundColor`. An app linked against 6.x that gives the table
  another view, or none, sees what is behind the table. One linked against 5.1
  or earlier goes on seeing the stripes on an iPhone until it sets the colour as
  well. An iPad of that day had them in the view alone; that is not measured,
  no iPad of the time being at hand, but follows from an iPad app that gives its
  table a view and writes in white on the dark popover behind it. Today the
  ground is the colour's, and stayed: it is made clear with the view
  (`aBackgroundViewReplaced`), for an app linked before 6.0 only where it is told
  it is on an iPad;
- a plain table is white, with a `backgroundView` as well. Today's UIKit takes
  the ground a table has by default away inside a popover, so for an app linked
  before iOS 7 it is set outright, as the table is made.

The stripes themselves are not drawn: a grouped table's ground is today's grey.
`check_what_is_behind_a_table_and_a_tabs_page` runs the rules on Mac Catalyst.

A nib of an SDK before iOS 5 may name the ground instead of spelling it: the
colour's entry holds `UIPatternSelector`, and in it the name of the `UIColor`
method that makes it. iOS 9 still reads that (`fw_nib_colour`). Today's UIKit does
not know the key and makes a clear colour of the entry, so a table out of such a
nib stood on what was behind it, mostly black. `theColourANibNames` in
`call_guest.mm` reads the four names there are of such grounds
(`groupTableViewBackgroundColor`, `scrollViewTexturedBackgroundColor`,
`viewFlipsideBackgroundColor`, `underPageBackgroundColor`) as the colours UIKit
still makes under them.

### When a tab bar controller loads its first page

`tools/devprobe/cases/fw_when_loaded.m` asks an iPhone of iOS 9 what is loaded by
the time a container is given its pages, and by the time it is on screen. By the
SDK the app was linked against:

- before 5.0, `-setViewControllers:` chooses nothing. `selectedIndex` is
  NSNotFound and no page is loaded until the controller's view appears, or, where
  that is on the screen already, until it is laid out. After a page has been
  chosen once, by the app or for it, the next pages are chosen among in the call;
- from 5.0 on the first page is chosen, and its view loaded, in the call, whether
  or not the controller's own view was. Today's UIKit does so for every app.

An app of the time made its pages, handed them over and then told each what it was
to show. Its first page's `-viewDidLoad` ran before that and found nothing: a board
game ended there. UIKit makes the choice by sending itself `-setSelectedIndex:`,
which is not passed on while such an app hands its pages over, and is sent again
from `-viewWillAppear:` or `-viewWillLayoutSubviews`
(`installTheErasChoiceOfATab` in `call_guest.mm`).
`check_a_tab_bar_controller_of_the_era_chooses_as_it_appears` runs it on Mac
Catalyst.

A navigation controller's page is loaded as the controller's view is laid out, for
every SDK. Today that is as the view goes into the window, a step earlier, and is
left so.

### What a scroll view shows near its edges

From iOS 26 UIKit blurs and fades what a scroll view shows near an edge that a
bar or the safe area is over. A guest that has a row of tabs of its own at the
top of a scroll view had it come out as a smear. The four effects are hidden
(`UIScrollEdgeEffect`) for each scroll view of the guest's windows, UIKit's
tables, text views and web views among them: as the window is adopted, and as
one comes into it later (`leaveEdgesAlone`). The launcher's own lists keep
theirs.

### A tab bar item's picture, in the room today's bar gives it

UIKit draws a tab bar item's picture at its own size in points, then as
now; it never draws one smaller, and nothing in SDK 27.3's headers
(`UITabBarItem.h`, `UIBarItem.h`, `UITabBar.h`, `UITabBarAppearance.h`)
names a size -- they speak only of how a picture is coloured. What changed
is the room around it. Measured on Mac Catalyst's UIKit (macOS 26.7), a
standalone UITabBar 320 across with a phone's traits forced on it
(Catalyst's own are a tablet's regular width, whose items are laid out
inline), each frame in the bar's space:

| | the era's design (`UITabBarButton`, which UIKit kept until iOS 18) | today's floating bar (iOS 26 and later) |
|---|---|---|
| 49-point bar | button 1..49; picture centred at 18.5; title 35..48; a 35x35 picture is 1..36 | a capsule 0..28 that clips; button 4..24; title 4..17; picture centred at 24, beneath it |
| 83-point bar (a phone's, with its home indicator) | picture centred at 35.5; title 69..82 | capsule 0..62; button 4..58; picture centred at 24; title 38..51 |
| item with no title | centred about where it is with one | centred in the button |
| `imageInsets` | move the picture, or shrink its frame | not read |
| a picture larger than the room | drawn at its own size | drawn at its own size |

So under a title the era's bar had about 35 points of height for the
picture, and an app of the era drew 35-point pictures for it; today's phone
bar has 28 -- the picture's centre is 24 points below the capsule's top and
14 above the title, and twice the smaller is 28 -- and a bar shorter than a
phone's 83 shrinks the capsule (21 points shorter than the bar) until
nothing with a title fits.
The era's layout was measured under the design UIKit kept until iOS 18, not
on a device of the era.

A guest's bar is read after UIKit has laid it out (`fitGuestTabPictures` in
`call_guest.mm`, after UITabBar's own `-layoutSubviews`): for each item,
where UIKit put its picture and its title, its button, and the part of the
bar that is seen -- the bar's bounds less every view between that clips or
has a mask. An item UIKit fitted, its picture seen whole and clear of its
title, is left as UIKit laid it out. One it did not is laid out again as the
era laid it out: the picture with its title right under it, the two a block
in the middle of what is seen of the item's button, a point inside its
edges, the picture as tall as that leaves above the title and never taller
than its own (`tabBlockIn`). The picture is drawn at that size on a clear
canvas whose middle is where UIKit puts the picture's, as far up or down it
as the block wants it (`tabPictureDrawnAt`, which keeps the picture's scale,
rendering mode, alignment insets and right-to-left turn); the title is moved
by the item's `titlePositionAdjustment`, which today's bar reads where it
does not read `imageInsets`. Neither of UIKit's rules is assumed: the next
layout is read again and what is still off is moved again, four times at
most for a size of bar. An item with a picture of its own for the chosen
state has the block made for the taller and each fitted to it; one whose
chosen state follows its picture (UIKit answers `-selectedImage` with
`-image` itself then) is left to follow it. An item whose title is beside
its picture (a tablet's, or a phone's turned) has its picture drawn down
where UIKit put it (`tabPictureFactor`). The item's own pictures and title
offset are kept with it and go back when the bar is another size, to be laid
out again; a picture the guest gives afterwards is its own. Nothing is a
number written here: the room is UIKit's own layout's.

In a bar shorter than UIKit's own the button is too short for that. Today's
bar lays its capsule along the bar's top 21 points short of its foot -- the
room a phone's home indicator takes, which a guest's window does not have --
and its buttons four points inside it: an app whose own `-sizeThatFits:`
answers 54 points had, on iOS 27.3, a capsule of 33 and buttons of 25, and
UIKit, which there stacks the picture and the title in the middle of the
button and gives the title what the picture leaves, squeezed the title to
four points under a picture of 35. No setting of UIKit's moves the capsule's
foot (the bar's layout margins, safe area and sizing were tried), so where an
item does not fit and its button would leave its picture less than its own
height and less than 25 points over its title, the capsule is given the
bar's whole height after UIKit has laid it out, every time it does
(`tabCapsuleToTheFoot`): the capsule, the views in it as tall as it was, and
the buttons and the views beside them as tall as the buttons were (the
selection's lens), each those points taller, and the buttons laid out again.
Only where the bar is as it was measured to be -- one view under the bar
holding every button, along its top and short of its foot; anything else is
left as UIKit laid it out. A phone's own 83-point bar keeps its capsule.

The item is then laid out in two steps, each read back from UIKit's next
layout. First the picture is only drawn to the block's size: on iOS 27.3
UIKit stacks the two itself, and a canvas taller than the picture would
squeeze the title again. Where that is not enough (Mac Catalyst 26.7 puts the
picture's middle 20 points below the button's top whatever its size and the
title on the button's foot), the picture is moved on its canvas -- the
canvas no taller than the button -- and the title by its offset. The title is
looked for anywhere in the button (iOS 27.3 holds it in a view of its own)
and measured at the height it would have unsqueezed.

Measured on Mac Catalyst with a phone's traits: in a phone's 83-point bar a
35x35 picture keeps its size and its title moves four points down, to its
foot; in a 54-point bar the capsule becomes 54, the buttons 46 and the
picture 31 over its title; in a 49-point bar, 26. The first version of this
drew the picture down where UIKit had centred it and left the title where
UIKit put it; the second laid the block out inside the 25-point button,
found no title on iOS 27.3 and drew the picture on a canvas taller than the
button. Both left the picture cut at the top and the title at the bottom of
such a bar.

A bar is the guest's when it was made for the guest (marked as it is made,
by the same test as the hooks above), the guest holds it or its delegate (a
tab bar controller's bar), its class is the guest's, or it is in a window
the guest has shown. The launcher's own bars are as UIKit draws them. The
first few bars a session lays out again are logged by default -- the
capsule as it was and is, each item's button, picture, title (its class and
its unsqueezed height) and title offset before each step, and each item as
it stays -- and `IOS32_BARWATCH` logs every one.

An app shows the overlap wherever a titled item's picture is taller than
28 points in a phone's bar -- a 30x30 runs a point into its title, a 35x35
three and a half, and one taller than 48 out of the capsule's top -- or has
a title at all in a bar shorter than UIKit's own: an app's own
`-sizeThatFits:` that answers a height of the era's, or a bar the guest
sized itself. A picture with no title has the capsule's whole height, 62
points in a phone's bar.

`check_a_guests_tab_bar_pictures_fit_in_the_bar` and
`check_the_room_for_a_tab_picture_is_read_from_uikits_layout` in
`tests/checks/objc_standins.py` run it on Mac Catalyst's UIKit with a
phone's traits, measuring the pictures by their pixels
(`_tab_picture_answers`). Not seen on a simulator or a device.

On Mac Catalyst 26.7 what an app sets on `[UITabBarItem appearance]` is
held for the era's button and its label (`UITabBarButton` and
`UITabBarButtonLabel`, guide class UITabBarItem, by UIKit's own
`+[_UIAppearance recursiveDescription]`) and reaches no button of the
floating bar, while the same title offset set on the item itself moves the
title. On iOS 27.3 it reached the launcher's floating bar (below). Either
way the title is read where it ends up.

### A guest's appearance proxies, applied in its windows only

The appearance proxies are the process's: what a guest sets on
`[UITabBar appearance]` and the rest would be on every bar made after it,
the launcher's and the next app's. A session records the guest's setters
under an appearance source of its own and takes them back at its end
(`beginGuestAppearance` and `endGuestAppearance` in
`class_lookup_appearance_shutdown.mm`). It does not count what it takes
back: UIKit keeps the setters in a tree that no published interface reads,
so the session's log no longer says how many there were or how many UIKit
still holds. Taking a source back takes its
setters out of UIKit's tree and nothing else: a value UIKit already applied
to a view stays on the view, and UIKit applies what it holds to a view
whenever the view comes into a window or its appearance is made invalid.
So the launcher's own tab bar, in the window behind the guest's, was given
what an app set on UITabBar's and UITabBarItem's proxies while the app ran,
and kept it -- reported as the launcher's two tabs coming back from an app
with their pictures pushed up and their titles small and cut. Measured on
Mac Catalyst 26.7: a bar of the launcher's given the guest's tint and
background kept both after the source was taken back and the setters
applied again, with UIKit saying "No appearance invocations have been
saved".

UIKit can keep a source to windows: a source that has windows
(`+[_UIAppearance _addWindow:forSource:]`, read back by `_windowsForSource:`)
has its setters applied to an object only where the window it is applied in
is one of them (read in the block of
`+_applyInvocationsTo:window:matchingSelector:onlySystemInvocations:`, which
`-[UIView _applyAppearanceInvocations]` asks with the view's own window). So
the session's source is given a placeholder as it is made, which no view is
ever in -- from then on nothing of the guest's is applied in a window of the
launcher's, nor to a view in no window -- and each window of the guest's as
`adoptWindow` adopts it, whose views are told their appearance is out of
date (`-_invalidateAppearance`) so that a setter made before the window was
adopted reaches them at their next layout. The end takes the windows and the
placeholder back with the setters (`appearanceSourceKeptToWindows`,
`keepGuestAppearanceIn`, `appearanceSourceLetGo`). A guest view hung in a
window of the launcher's has none of the guest's appearance; nor has a
dialogue stand-in's window, which is the launcher's. Where UIKit has no
`_addWindow:forSource:` the session says so once and the setters reach the
launcher's views while the guest runs, as before.

That was not all of it. The launcher's tab bar still came back changed on
iOS 27.3 after such an app had run twice, and the second session's end had
not said it took anything back. A bar item is no view, and its proxy is one
of its own (`_UIBarItemAppearance`): what is set on
`[UITabBarItem appearance]` goes to a proxy of each view class the item is
drawn with (`_blindViewAppearances`: the button and the title's label), and
those are in UIKit's tree. `+_removeInvocationsForSource:` takes a source's
setters out of the tree and drops every proxy left with none -- but the bar
item's proxy is kept in a tree of its own
(`+[_UIBarItemAppearance _rootAppearancesNode]`), is never dropped, and
still holds the view proxies that were. From the second session of a
process on, what a guest set on UITabBarItem's proxy went to proxies no
longer in the tree: nothing counted it, nothing took it back, and the
proxy's getters answered it for good (measured on Mac Catalyst 26.7: after a
second and a third session each set a title offset and a font and was taken
back, the proxy answered that session's offset and font and the tree held
none of them). So the bar item proxies are made again as each session begins
and ends (`barItemAppearancesAfresh`), their view proxies cleared of the
session's source first, wherever they are; the next `[UITabBarItem appearance]`
makes one whose view proxies are in the tree again.

And because a bar can take an appearance's values by ways that are not the
proxies' application to a view in a window -- the proxy's getters, an
appearance object UIKit makes while the guest's values are current -- the
launcher's own tab bars are noted as a session begins (`tabBarLooksIn`: the
bar's tint, unselected tint, bar tint, background, shadow and selection
images and appearances, and each item's title offset, title attributes for
four states, image insets, badge colour and appearances) and put back as it
ends where they differ (`tabBarLooksPutBack`), each bar then given its
appearance again whole, which lays its items out afresh.

What a guest changes on a bar of the launcher's is not only its appearance.
A category of the guest's on `-[UITabBar sizeThatFits:]` is the process's
while the guest runs, and the launcher's tab bar, laid out behind the
guest's window, was given the 54 points the guest answered: a capsule of 33,
buttons of 25, and its titles squeezed small over its pictures -- the same
shape as the guest's own bar. The session puts the category back at its end,
but a size a bar was laid out at stays when what gave it is gone; with the
appearance all as it was, the launcher's horizontal bar on an unfolded Duo
still came back that way (the vertical bar on a folded one is laid out
otherwise and came back whole). So the launcher's bars are put back by
`putLauncherTabBarsBack`, which `shutdown` calls after it has put back the
methods the guest displaced: the appearance as above, then the bar's owner
-- its tab bar controller's view, else its superview -- laid out again,
which asks the bar its size of UIKit again.

A layout was not enough on iOS 27.3. A Duo folded (the launcher's bar a
vertical capsule) and opened while the guest ran gave back a horizontal bar
669x54 at 0,897 with its titles 4.3 high, the bar laid out again and still
so, and right only once the posture changed again. Read from that, iOS
27.3's controller asks the bar its height again when its size, its traits
or the bar's visibility change, not at a layout, and the 54 had come in at
one of those while the category stood -- the launcher's TabView hides the
bar for the session (`.toolbar(.hidden, for: .tabBar)`, which on Mac
Catalyst sets the controller's `tabBarHidden`) and shows it again as the
session ends, before it is shut down. So where a bar is still not as it was
after the layout, its tab bar controller is told to hide it and show it
again, unanimated (iOS 18 and later), which leaves it shown or hidden as
SwiftUI had it. Of the public ways, measured on Mac Catalyst with a phone's
traits, a change of the bar's visibility is the one that runs the
controller's layout for the status bar and the orientation
(`_updateLayoutForStatusBarAndInterfaceOrientation`, the way a turn takes)
and asks `-sizeThatFits:` again; a layout of the controller's view (on
Catalyst, though, that asks again too), the status bar's or the home
indicator's update, the additional safe area and the minimise behaviour do
not, nor `viewWillTransitionToSize:` called without the window's transition.
Where the bar still is not as it was after that and its owner is the size
it was, it is given the frame it had, as before -- which is what a bar with
no tab bar controller gets.

The bar's frame, and each title's text, font size and frame, are noted with
the rest as the session begins and compared as it ends. The end says in one
line, for each bar, what it put back; where its frame was not as it was
after the layout, the frame laid out, what the controller sized it to and
whether it was left shown or hidden, and the frame it had if it was given
that; and its titles -- "as before the session" with their font and frame,
or before and after -- which bars were made during the session (with their
first item's title offset and font), and what UIKit still holds.

`check_a_guests_appearance_is_applied_in_its_windows_only` runs it on Mac
Catalyst's UIKit (`_appearance_window_answers`): Catalyst makes no window
outside an application, so a view stands for each window and the setters
are applied to every view in it as UIKit applies them in a window; and a
second and a third session set UITabBarItem's proxy.
`check_the_launchers_tab_bar_is_sized_again_after_the_session` runs the put
back on a real UITabBarController with a phone's traits
(`_launcher_tab_bar_answers`): the bar hidden for a session in which a
category answers 54, its window made 669x951 from 320x568, shown again with
the category still there, and put back. Catalyst's own controller asks the
bar again at every layout of its view, so it is run as it is and as a
subclass that keeps its bar's height until its size or the bar's visibility
changes, as iOS 27.3's was seen to; in each the bar must end where UIKit
puts it at that size, stay there laid out again, and be left shown or
hidden as it was. The put back before this change left the second at 669x54.
Not seen on a simulator or a device.

## A screen of the host's the guest presents

A guest's window is scaled to the screen the guest is told it has
(`GuestTransition.resting` in `ios32/GuestChrome.swift`), so whatever is
presented into it is laid out in the guest's points, magnified, and cut at
the window's edges. That is right for the guest's own drawing and wrong for
a screen that is the host's: the camera, the photo library, a document's
preview, the App Store's page. A landscape game of iOS 4 that presents a
UIImagePickerController from a plain UIViewController of its own had, on
the iOS 27.2 simulator, the camera's shutter and mode dial, and later the
photo library's white loading panel, come up 480x320 in the middle of the
display, letterboxed, where any app of today shows them across it.

The rule is that a guest asking for a feature of the host's that has an
interface of its own gets the host's interface, as the host shows it. The
composers, the share sheet and the alert controller were already put up
from the dialogue window, `Ios32HostWindow`, which carries no transform and
sits over the guest's windows (`Ios32HostPresenter` in
`core/src/bridge/objc_bridge/standins_alerts_popovers.mm`); the stand-ins
for UIAlertView, UIActionSheet, the popover, Game Center's two screens, the
media picker and the posting screens put their interface there too. Now
every screen on a list of the host's features goes there (`Ios32SideOf`):
UIImagePickerController, UIVideoEditorController,
UIReferenceLibraryViewController, UIDocumentPickerViewController and
UIDocumentMenuViewController, QLPreviewController, SKStoreProductViewController,
SFSafariViewController, the Game Center screens without a stand-in
(GKGameCenterViewController and the matchmakers and friend request), the
AddressBookUI and ContactsUI screens, EventKitUI's, and
PKAddPassesViewController -- and UIKit's own UINavigationController around
one of them, which is how the era's documentation presented a contact's
card. It is a list, matched by descent, and not "every class from the
presented one up to UIViewController is the framework's": that rule takes in
the framework's containers, which hold the guest's drawing, and leaves out a
guest's subclass of the picker, which is still the host's camera.

Two kinds stay in the guest's window. A camera whose controls the guest has
taken over (`showsCameraControls` NO) or that carries an overlay of the
guest's is the guest's drawing over a preview: on the host's side the
overlay would come up the guest's size in a corner. And a navigation
controller of the guest's own class, or around a controller of the guest's,
is the guest's. Whether the guest gave a camera an overlay is what it sent
to `-setCameraOverlayView:`, written down there
(`Ios32WatchTheCamerasSetters`), and not what `-cameraOverlayView` answers:
today's UIKit answers it, for a camera nobody gave an overlay, with an
empty view of its own -- a UIView of no size and no subviews, made anew even
after `-setCameraOverlayView:nil` -- where iOS 4's answered nil (measured on
Mac Catalyst's UIKit, which calls neither setter itself). The first form of
the rule asked the getter, and on the iOS 27.2 simulator such a game's
camera, the system's controls and all, stayed in the guest's window while
its photo library moved. The controls are asked of `-showsCameraControls`,
which answers truly. A camera kept in the guest's window says why in the
log ("..., a camera, is kept in the guest's window: the guest gave it an
overlay of its own" or "turned its controls off"), and so does any screen of
the host's kept there for want of a scene to put a dialogue window on.

A screen is moved in three places, which are every way a presentation on a
guest's controller reaches UIKit: the presentation arm in msgSend, for
`-presentModalViewController:animated:` and
`-presentViewController:animated:completion:` sent by the guest, which swaps
the receiver for the dialogue window's controller so the guest's `animated:`
and completion go through as they are; the modal queue, for one asked for
while a change was under way; and the hook on
`-presentViewController:animated:completion:` in `bindClasses`, for what
UIKit presents on a guest's controller without a send of the guest's -- a
document interaction controller's preview, a web page's file picker -- but
only from a controller in one of the guest's windows, since the launcher
presents screens of the host's of its own. The move
(`Ios32MoveFromTheGuest`) leaves the screen's style as it brought it --
what today's UIKit makes of it for an app of today -- where a presentation
of the guest's own is made full screen; points a popover at what the guest
pointed at, carried across through the screen (the middle, with no arrow,
where that is not on screen), as the popover stand-in does -- a bar button
item being its custom view where it has one and otherwise its place as
iOS 17's `-frameInView:` gives it, and on iOS 16, which has no such
question, an item without a custom view being pointed at as one not on
screen (`Ios32BarItemFrameIn`); and marks the
screen as a presentation of the guest's on the dialogue window's side, so
that `Ios32StandsAsItIs` answers its orientation question: a camera
supports portrait alone, a landscape game's launcher is held to landscape,
and UIKit would otherwise raise "no common orientation with the
application". It is shown in the orientation the scene is in. The guest's
picture stays where it is underneath, not turned and not resized, and none
of what is done to a presentation of the guest's own -- the safe area
taken back, a portrait view turned on its side (`standAPortraitModalUpright`),
the fit of a view to the guest's points -- is done to a moved screen or to
anything inside it (`Ios32IsMovedToTheHost`, asked by
`isLauncherController`).

The guest goes on as it did. Its delegate is told by UIKit, which does not
care which window the screen is in. The controller it presented the screen
on is kept on the screen (`kIos32MovedFrom`), and that controller's
`-dismissModalViewControllerAnimated:` and
`-dismissViewControllerAnimated:completion:` go to what presents the screen,
as its `-modalViewController` and `-presentedViewController` answer the
screen -- from a send of the guest's (the arm in msgSend) and from UIKit's
own dismissals of that controller (the dismissal hooks, through
`Ios32DismissalGoesTo`) -- but only while the controller has nothing of its
own presented. `[[picker parentViewController]
dismissModalViewControllerAnimated:]`, the era's other way, reaches the
dialogue window's controller through the era's `-parentViewController`. The
alert controller and the share sheet keep the guest's controller too. A
deprecated present or dismissal of the guest's waits while a screen moved
from that controller is on its way up or down, as it waits for one in its
window (`modalChangeUnderWay`), and the dialogue window presents from the
top of what it has up short of a screen on its way down, which would take
down with it what it presented (`Ios32HostPresenter`); UIKit puts a
presentation asked of the one under it off until the dismissal is over. So
a picker dismissed and a composer presented on the line after should both
come up; that has not been seen yet. What still waits as the session ends is
dropped (`dropModalQueues`): made later, it would be a change of screens
that have been taken apart.

UIKit puts a dismissal off too, where it is asked for from inside the
completion of the presentation it ends, and until it starts the controller
says it is not being dismissed. An app whose alert only covers a wait takes it
down from its own `-didPresentAlertView:` and shows its menu, an action sheet,
on the line after; the sheet was presented from the alert, the alert went, and
the sheet stayed on the screen with nothing presenting it, where a touch went
through it to the guest. A controller of the dialogue window is marked from the
call of its dismissal to the end of it now (`Ios32NoteADismissal`); nothing is
presented from one that is marked, and a presentation from the controller under
it is kept until it has gone and made then (`Ios32WaitsForADismissal`), unless
its own dismissal or the session's end comes first. The delegates hear what an
iPhone 5's heard (`tools/devprobe`, `alert_then_sheet`): that the alert went,
and then that the sheet is up. A
picker the guest put in a UIPopoverController on an iPad was already the
popover stand-in's, on the dialogue window, and still is. What is left up
when the session ends goes with the dialogue window's contents
(`Ios32DismissAlerts`).

`IOS32_HOST_SCREENS=0` (docs/debugging.md) puts them up in the guest's
window as before: only the composers, the share sheet and the alert
controller go to the host's side, from the arm in msgSend alone.
`check_a_host_screen_goes_up_on_the_hosts_side`,
`check_a_moved_screen_is_taken_down_where_it_is` and
`check_the_host_screens_switch_keeps_them_in_the_guests_window` run the
list, the move and the walk that finds a moved screen, cut from the
bridge, on Mac Catalyst's UIKit, with and without the switch;
`check_every_way_up_moves_a_host_screen` reads the three places and the
hooks, which run only in the app.

## The way out beside the picture or over it

The way out sits at the far end of a strip the launcher keeps inside the
safe area -- across the top when the display is upright, down the trailing
side when it is turned -- and the guest's picture is fitted into what is
left. Where keeping the strip would make the picture smaller than the
display allows -- an iPad app on an iPad, an app that Use the whole screen tells the
safe area -- the strip is given up and the picture has the whole safe area
(`GuestTransition.controlsOverlap`). That used to be taken to mean that the
way out was over the picture: drawn at half strength, its forty points not
claimed, and pressed by a hold watched on the guest's windows.

It is not the same thing. A phone app told 320x568 on the open iPhone Duo's
inner display, upright -- 669x951 points, a safe area 835 high -- is held
by the display's height, so the strip across the top would shrink it and is
given up; the picture, on the middle of the glass, is 470 points wide, with
99 points of black on either side, and the way out at the top right of the
safe area is in that black. The window over the guest did not claim it,
since it was "over the picture", and the hold is watched on the guest's
windows, which end where the picture does: a touch there went to the
launcher's own window under everything, and nothing answered it -- the ✕
was drawn and did nothing. Turned, the strip down the side costs a picture
held by the height nothing, so it was kept and the ✕ worked; on the closed
phone's cover, a picture told the safe area by Use the whole screen is under the ✕,
and the hold is seen there. A phone app on a tablet upright is the same
shape of thing, with the picture reaching under three points of the ✕'s
edge.

So the way out is placed and judged by where the picture is
(`WayOutPlace` in `ios32/GuestChrome.swift`, from `GuestTransition.wayOut`;
the picture is the screen the guest was told, placed by the arithmetic that
places its windows, `GuestTransition.picture`):

- Where the picture does not reach it, it is beside it: lit, claimed, a tap.
- Where the picture reaches it and the safe area has room beside the
  picture -- to the trailing side, or above, the two ways that keep it in
  its corner -- it is moved off it there, by the shorter way and four points
  clear of the artwork, and is beside it.
- Otherwise it is moved wholly onto the picture, by as little as that
  takes, and is over it: half lit, not claimed, a hold.

Never across the picture's edge, since part of a way out there answers
neither a tap nor a hold. And never out of the safe area: the corner is in
it, the moves stay in it, and so does the picture. That is also what keeps
it off iOS 27.1's vertical bar, whose leading or trailing inset the system
adds to the safe area (`UIViewController.h`,
`preferredVerticalBarBehavior`) -- where there is such a bar, or where the
launcher's navigation bar is beside the status bar above the safe area, the
way out is an item of it instead (below). The log says which form the way out takes,
with the two rectangles ("the way out at ... is beside the guest's picture
(...): a tap on it asks", "... is over the guest's picture (...): a tap
there is the guest's, and the way out is held two seconds to ask"). While
the way out is an item of a bar of the launcher's, the one over the guest is
neither drawn nor claimed, and the line says so and where it would be, never
how it is pressed ("the way out over the guest is not drawn and cannot be
pressed while the way out is an item of the launcher's navigation bar;
drawn, it would be at ..., beside the guest's picture (...)", or its
vertical bar, or over the picture). The line is said again whenever it would
read differently -- the form, where the way out or the picture is, or the
bar -- so the Duo opened, closed or turned has it said again where the
picture has not moved.

The ring a hold draws is on the way out's own rim (`GuestHoldRing.frame`),
where it was five points outside it. Turned, the way out is hard against the
safe area's trailing edge, and the ring went five points into the sensor
housing's inset; upright, the way out is two points below the top of the
strip, and the ring went three into the status bar's. Moving the way out in
by the ring's width instead would have moved it for a ring that is there
only while it is held -- and a hold can begin on a way out in its strip, a
moment after a screen of the host's came up under it (below), where it would
have had to move from under the finger. On the rim, the place and the forty
points a finger presses are as they were.

`check_the_way_out_is_beside_the_picture_or_wholly_on_it` cuts the strip,
the room, the fit, the picture, the place and the ring from
`ios32/GuestChrome.swift` and runs them over stand-ins for the scene and the
runtime: the open Duo upright (the safe area of the user's screenshot),
upright and turned with a vertical bar's inset, turned, and closed; a phone;
a tablet; an iPad app on an iPad. On each the way out and its ring are in
the safe area and clear of the vertical bar, and every point of the way out
is answered: beside the picture by the window over the guest, over it by the
guest's windows under the whole of it.

## The way out in the launcher's vertical bar or across the top

On the iPhone Duo closed, and open and turned, iOS 27.1 puts a vertical bar
beside the launcher: the status bar stands on its side in a column at the
leading or trailing edge, the column is added to the safe area on that side
(`UIViewController.h`, `preferredVerticalBarBehavior`), and what of the
launcher's toolbar can go on either axis -- a button labelled with a
picture, the ＋ of Edit -- is put in it. On the Duo open and upright there is
no vertical bar, and iOS 27 puts the launcher's navigation bar -- Edit on the
left, the title Apps in the middle, the ＋ on the right -- in the row the
status bar is in, at the top of the screen and above the safe area. On the
user's simulator (iOS 27.3, a scene of 669x951 points) the window's safe
area starts at 82; the navigation bar starts at 24 and is 110.67 tall; its
row of items is from 24 to 82, and the launcher's large title is below it,
from 82 to 134.67, inside the safe area. A navigation bar there takes
nothing of the room the guest's picture is placed in -- the large title is
under the launcher's black with the rest -- as the column does not. In both,
the way out is a button of the launcher's own toolbar (`WayOutBarItem` in
`ios32/GuestChrome.swift`, on both tabs' stacks, at the ＋'s placement), and
the system puts it where it puts the ＋: in the column, or at the trailing
end of the band across the top. The one drawn over the guest is not drawn,
not claimed, not read out and not held, and the log's line of its place
says so rather than how it would be pressed (above). A tap on the item
asks, as the ✕ does.

Which there is, is one answer (`GuestControls.inTheBar`,
`WayOutInTheBar.bar`), of what the system says and never of the bars or
their items. A column first: the trait `UITraitCollection.verticalBarEdge`
of the launcher's window -- "the system's preferred edge regardless of
whether a vertical bar is currently visible" -- and the column the safe area
has on that side (`WayOutInTheBar.column`). Otherwise the band
(`WayOutInTheBar.band`): where the system put the top of the launcher's
navigation bar -- the bar of the stack on the screen
(`GuestTransition.navigationBarTop`) -- against the top of the window's safe
area, in the window's coordinates. Where the bar starts above the safe area
(by more than half a point), the system has put it beside the status bar, in
the window's top inset, and the band is that inset, the whole width of the
scene. Where it starts where the safe area does, the bar is under the status
bar, inside the safe area -- a phone, both at 59; a phone turned, both at 0;
a tablet, both at 24 -- and an item there would cost the picture the bar's
height. Only the bar's top is read, never its height and never the safe area
of what is under it. The first form of this compared the latter with the
window's, taking a bar in the status bar's row to leave what is under it its
safe area from 82; but the launcher's titles are large, the large title
hangs below the row of items to 134.67, and the band was never found: on the
Duo the caller saw the way out drawn over the guest and the log say so.
Those, a navigation bar hidden, an edge with no column there, an edge a
later system adds and a system before 27.1 have the way out drawn over the
guest, as above. The item, the launcher's black, its own items, the way out
over the guest and the window's claims are all made from that answer, so
there is always exactly one way out. Nothing of the bars or their items is
measured: where in the column or the band the item is, and how far a Liquid
Glass button grows when it is pressed, are the system's. The answer is asked
when the overlay goes up -- before the push, so the item is where it stays
from the session's first frame and the way out does not move once the app
has started -- at every tick of the follower, when the dialogue window says
what it holds changed, and when the launcher's window says its traits that
decide the bar's edge changed (`registerForTraitChanges` with
`systemTraitsAffectingVerticalBarEdge`), as they do when the Duo is opened,
closed or turned: the way out goes from the column to the band to the one
drawn over the guest and back with the posture.

The launcher's window is at the back, under the guest's, and a touch in the
column or the band reaches the item only if nothing in front is over it. The
guest's windows are the picture's size and the picture is placed in the safe
area, which the column and the band are outside of. The window over the
guest claims nothing. The two windows of the project's that cover the whole
scene in front of the launcher's -- the bridge's dialogue window, whose
dimming takes every touch while a guest's notice is up, and the launch card
-- are given the rest of the scene beside the column or below the band
(`WayOutInTheBar.room`, `GuestChromeWindow.keepOutOfTheBar`). The dialogue
window is the bridge's and is fitted by the bridge at each presentation, so
the launcher puts the room on its own window's layer under
`Ios32DialogueRoomKey()` (`core/include/ios32/host_windows.h`) and the
bridge reads it there (`Ios32DialogueRoom`); nothing else is shared. A
notice an app puts up as it starts, of a service that has ended, leaves the
item to be pressed. What is put up in the dialogue window is at the host's
size as before, in the rest of the scene; elsewhere the window is the whole
scene, as it always was.

The launcher's black is `GuestBackdrop`, in the launcher's own window over
everything of the launcher's -- the list, its title, Edit and the tab bar are
under it, and the title keeps its shape. Where a bar holds the way out it
reaches past the safe area on the three other edges and not into the column
or the band, and under the bar, in the column or the band alone, the
launcher's content is black (`WayOutBarGround`), so the item is over black
as the rest of the margin is. Nothing is cut round the item, so nothing of
it is cut off: the column is the whole height of the window and the band
its whole width, as the system made them. The column or the band alone,
because while the push plays the list beside it is still in sight and the
backdrop is on its way over it. Beside a vertical bar, Edit and the title are
not in the column and are under the black. In the band they are in the bar
with the item, so for as long as the band is the way out's each stack's
title is empty (`LauncherTitle`, which the stacks are titled with) and Edit
and the ＋ are not offered (`LauncherBarItem`, the launcher's own items of a
stack's bar); both observe the answer as the backdrop does. The band shows
the status bar, as the system draws it, and the way out, and nothing of the
launcher's. The title is emptied, never made another shape: the bar keeps
its height, a large title stays a large one, and the words are back where
they were once the band is not the way out's. Emptied rather than taken out
of the bar, because `toolbar(removing: .title)` left a navigation bar's
title where it was on Mac Catalyst's UIKit, and a title set further out than
the stack's own does not reach the bar. And a status bar on its side is not
counted as a band across the top (`GuestTransition.statusBarBand`).

`check_the_way_out_is_an_item_of_the_vertical_bar` runs `WayOutInTheBar`'s
column with the placement on the Mac through the Duo's postures -- closed,
opened upright, opened and turned with the bar at either edge, right to
left, a bar the trait prefers and the system has not put up -- and, on Mac
Catalyst's UIKit, the follower's answer, the window over the guest's claims,
the room on the overlay's layer and the dialogue window, the bridge's
reading of it and its dialogue window, and the launcher's black, its own
items and title and the item in a hosting controller given the column or
the band as a safe area inset (Catalyst puts no vertical bar up and no
navigation bar beside the status bar, so the item the system would put
there is a button), with a guest's alert and then the camera up in the
dialogue window, with real touches sent to the window UIKit would give them
to. Its stack has a large title, as the launcher's have, and the bar's top
is read where the bar is; in the band -- where the follower is given the
Duo's numbers, since Catalyst draws the bar under the inset -- the bar shows
neither Edit nor the title's words, the large title kept as tall, and closed
again the title is back, the bar as tall and the safe area under it where it
was. `check_the_way_out_is_an_item_of_the_band_across_the_top` runs
`WayOutInTheBar.bar` with the placement through the open Duo upright (the
band, with a large title and an inline one, three kinds of app, and the bar
a third of a point lower; a bar under the status bar or hidden, the way out
over the guest), the Duo turned and closed (the column), and a phone upright
with a large and an inline title and its bar a third of a point above the
safe area, a phone turned, a tablet and a bar preferred and not put up (the
way out over the guest), and reads the rest as text.

## The way out over a screen of the host's

The launcher's way out, the ✕, is in front of every window over a guest, the
dialogue window included (`core/include/ios32/host_windows.h`). It has two
forms. Beside the guest's picture -- in a strip of its own, or in the black
a picture leaves -- it is lit, the window over the guest claims its forty
points, and a tap asks whether to quit. Over something -- the picture of a
guest that has no room for the strip, where that picture is under it
(above) -- it is drawn at half strength, its forty points are not claimed,
so a tap there is the guest's, and it asks after a hold of two seconds,
watched by a recogniser that takes the touch back from whatever had it
(`GuestHoldToLeave`), with VoiceOver's activation as well.

A screen moved to the host's side (above) is drawn in the dialogue window,
under the way out. The camera comes up full screen: over the strip as well
as the picture, with its switch between the two cameras at its top right,
under the ✕. The way out was judged against the guest's picture alone, so it
kept the strip's form, and a tap meant for the switch asked whether to quit.

So a screen of the host's under the way out is something it is over, as the
picture is (`WayOutOverHostScreens` in `ios32/GuestChrome.swift`). While a
controller the dialogue window has up -- up the chain from its root, short of
one on its way down, as `Ios32HostPresenter` counts them -- has a view whose
own rectangle, carried into the overlay's coordinates, reaches the way out's,
the way out takes the form it has over the picture: half lit, a tap at it
going through to the screen, and a hold of two seconds asking. The hold is
watched on the dialogue window as well as on the guest's, since that is the
window the touch there goes to, and it cancels the touch in the screen's views
as it does in the guest's. When the screen goes, or no longer reaches the
corner, the way out is what the picture makes it again.

Every screen of the host's that reaches the corner counts, by where it is
and not by what it is: the camera; the photo library's sheet, a composer or
a share sheet where its top reaches the corner -- a composer's send button
is at its top right; an alert controller's action sheet; a popover pointed
there. Each has controls of its own under the ✕, and a tap the way out took
would be one of them lost. The measure is the presented view and not its
presentation's dimming, which lies over the whole window and takes every
touch: a centred alert, whose box is in the middle, leaves the way out lit and
pressed by a tap -- the one way out of an app whose alert cannot be answered,
which is why the way out is in front of the dialogue window at all -- and so
does a sheet or a popover that does not reach the corner.

It is asked three ways, so that neither a tap nor the drawing waits for
anything. The dialogue window says what it holds changed
(`Ios32DialogueWindowChangedNotification`): a presentation's container is
added to it as the presentation begins and taken out as its dismissal ends,
and a turn or a new size lays it out, and each posts a turn of the main queue
later, by which UIKit has given what came in the frame its animation ends at;
the launcher then puts the hold on the window and asks
(`GuestChromeWindow.dialogueWindowChanged`). The overlay's hit test asks again
at every touch, so a screen that came up or grew under the corner a moment
ago has the first tap there -- a sheet dragged taller changes no window's
layout. And the follower asks at its twice-a-second tick, after it has placed
the control, so a turn that moves the ✕ is asked where it now is. The log
says each change ("<class>, a screen on the host's side, is over the way
out: ..." and "no screen on the host's side is over the way out any more:
..."). While the way out is an item of a bar of the launcher's (above) the
question is not asked, and nothing is said of
how the ✕, which is not drawn, is pressed: a screen said to be over it as
the bar takes it is closed by "the way out over the guest is not drawn while
the way out is an item of the launcher's bar, so whether a screen on the
host's side is over it is not asked", and nothing more is said of screens
until the ✕ is drawn again, when a screen still over it is said to be over
it again.

The hold on the dialogue window also mends what the picture's form had
missed: over a guest's picture with an alert up, the alert's dimming took the
touch at the ✕ and no hold was watched there, so only VoiceOver could ask.
`IOS32_WAY_OUT_OVER_HOST_SCREENS=0` (docs/debugging.md) judges the way out by
the picture alone and puts no hold on the dialogue window, as before.
`check_the_way_out_over_a_screen_of_the_hosts_is_held` runs the overlay, its
claims, the question, the hold and the watch, cut from
`ios32/GuestChrome.swift`, with the dialogue window cut from the bridge, on
Mac Catalyst's UIKit, pressing with real touches (`ios32/CrawlTouch.m`): the
camera full screen, the dialogue window narrowed and widened, a centred
alert, a sheet that grows, a camera over a sheet, and the picture's form
before and after, with and without the switch.

## A window the size of its scene

UIKit keeps a mark on every window: whether its frame, transform and all,
is the size of its scene (`-[UIWindow _isSceneSized]`). It measures that in
`-[UIWindow _updateIsSceneSizedFlag]` when the window enters the scene and on
`-setFrame:` and `-setBounds:`, and not on `-setCenter:` or `-setTransform:`.
Whenever the scene's metrics are worked out again --
`-[UIWindowScene _computeMetrics:]`, which a turn and a return from the
background both reach, with or without a change of size -- each window gets
`-[UIWindow _sceneBoundsDidChange]`, and one that has the mark and a root
controller is given the scene's rectangle as its frame. Measured with Mac
Catalyst's UIKit: a window with no root is left alone, and so is one smaller
than its scene.

A guest's window enters the host's scene at the size the guest made it, and
the launcher places it by its centre and a transform alone, so as not to lay
the guest out again. An iPad app told 768x1024 on an iPad whose scene is
768x1024 therefore entered at exactly the scene's size and kept the mark
through its placement at 0.98 below the status bar. The first half turn, or
the first return from the background, gave it the scene's frame under the
fit -- bounds of 783x1044, the picture drawn from the top left corner over the
status bar, a margin to the right and below -- and turning back wrote the
same frame again.

So every placement ends with `w.bounds = w.bounds` (`keepOutOfTheScenesResize`
in `ios32/GuestChrome.swift`): a `-setBounds:` of the same size, which UIKit
measures at the frame the window now has, and the mark goes. Measured: the
write lays nothing out, and the window then stays where it was put through a
recomputation of the scene's metrics. A window placed exactly over the scene
keeps the mark, which is harmless: what UIKit would write is where it is.
The overlay is the scene's size on purpose and is left alone.
`IOS32_SCENE_SIZED_WINDOWS=1` (docs/debugging.md) leaves the mark as it was.
`check_uikit_resizes_a_rooted_scene_sized_window` builds a small Catalyst app
with the write cut from the launcher and asks UIKit both halves; the
follower also places the guest's windows again on a change of the scene's
orientation, of the safe area, or of a placed window's size
(`GuestControls.place`).

## A window that stayed upright

UIKit of iPhone OS 3 turned the view of a controller and nothing else, and
UIScreen answered 320x480 however the phone was held. A window with no
controller in it stayed upright, and a library that put a panel up in a
window of its own turned the panel itself, in that upright window's
coordinates, for the orientation it was told. A social SDK's notice is
made that way: a UIWindow made with `-init` and framed as
`[UIScreen mainScreen].bounds`, 320x480, no root controller, and a 300x150
panel in it given `CGAffineTransformMake(0, 1, -1, 0, 0, 0)` for
LandscapeRight and put at the upright window's right edge, its middle
near (245, 240). The hand that held the phone sideways made that edge the
top, and the panel was upright at the top of the landscape picture.

A guest built before iOS 8 whose plist or controller says landscape is
handed the landscape screen here, and the launcher's quarter turn of a
window was the session's: only a guest that turns its own world had its
windows turned. The notice's window was placed unturned, the guest's
`-setFrame:` of the upright screen became its bounds under the launcher's
scale (the window-frame arm in `msgsend_body_6.mm`), and the follower then
made it the landscape screen's shape, which moved none of what it held:
the panel lay on its side at the picture's edge. The bridge's levelling of
a turned view (`unturnWindowOverlay`, `undoEraTurns`) is for a view the
window's size or its transpose -- a screen's content -- and a 300x150 panel
is neither, rightly: undone view by view, the turn would come back, since
the library writes the panel's transform again in the upright window's
terms each time it shows a notice.

So the decision is made per window, as the era made it. A window is kept
upright where the guest was linked before iOS 8 and handed the landscape
screen, the window has no root controller and no controller's view straight
in it, its bounds are the upright screen the guest is told (320x480, or
320x568, or 768x1024 for an iPad), and a view straight in it carries the
quarter turn of the orientation the guest is told -- [0,1,-1,0] for 3,
[0,-1,1,0] for 4 -- and is neither the window's size nor its transpose.
That is `aWindowStaysUpright` in the core, asked by
`reconsiderUprightWindow` (`run_loop_chrome.mm`) of each view in the
window, which keeps the answer on the window's layer under
"ios32UprightWindow" -- the launcher reads it there, as it reads a film
window's turn. The bridge asks again on the next turn of the main queue
after the guest frames one of its windows, turns a view straight in one or
adds a view to one (`Ios32AWindowMayStandUpright`), and the launcher places
a window whose answer changed at once (`GuestTransition.placeAgain`); every
fit and settle asks too, and the follower's tick catches what no send said.

Such a window keeps its bounds and is given the launcher's quarter turn
(`launchersFit`, `staysUpright`): `fitted` measures it with its sides
swapped, so it covers the picture every other window covers, at the same
scale and middle; the placement, the follower and the settle give it the
upright screen as its size (`guestScreen(for:)`), so it is never made
480x320 and the follower does not say it was resized; `undoEraTurns` looks
only at windows the long side across and never reaches it. The panel then
lies upright at the top of the picture, a press reaches its buttons through
the window's transform as for any turned window, and a text field in it
takes the text it is given. The host's keyboard it brings up is in a window
of the scene's own and is not turned with the guest's; that it lies along
the picture's bottom as before is yet to be seen on a simulator. `IOS32_UPRIGHT_WINDOWS=0` (docs/debugging.md)
keeps no window upright, and `m32run --upright-window` answers the rule for
any window. `check_a_window_with_a_turned_panel_stays_upright` asks the table
and reads where it is asked;
`check_a_window_kept_upright_is_turned_whole` runs the launcher's
placement, cut from `ios32/GuestChrome.swift`, on such a window in Mac
Catalyst's UIKit and presses the panel's button.

## A window the app turns

A window of the era lay in the upright screen with nothing between the two. On an
iPhone 5 (`tools/devprobe/cases/fw_window_turn.m`) `-transform` answers the identity
until the app sets another, and then that one, whatever the status bar says and whether
or not there is a root controller; `-center` stays where it was, and `-frame` is the box
of the bounds under the turn. Apps drew a landscape by it in two ways. One game of iPhone
OS 2 turns its window a quarter and gives it 480x320 bounds; another reads its window's
transform, adds a quarter to it and gives that to its GL view.

Here a window is fitted to the display by its transform: a scale and, for a guest that
turns its own world, a quarter turn. The second game was given the fit where it expected
the identity, and its picture came up on its side, too large and cut off. The first
one's turn took the fit's place until the next settle, and was lost there.

So the two are kept apart (`window_places.mm`). The guest's turn is on the window's
layer, "ios32GuestTurn"; the window carries that turn and then the fit, which every
placement puts there (`GuestTransition.resting`); and the guest reads its own.
`-setFrame:`, `-setCenter:` and `-setBounds:` go through the fit the same way, with the
corner the guest gave its window on the layer too, "ios32GuestOrigin". A quarter turn of
the guest's says which way up its picture is, as one of its root view does, so the
launcher turns the window back by that (`quarterTurn(for:)`), and the bounds, the long
side across, are left alone. In a guest handed the landscape screen, a window it turns a
quarter is an upright one ("A window that stayed upright").

**A window smaller than the screen**, a notice of 160x160 or a strip of 320x20 over the
status bar, was not placed at all: it was drawn unscaled, with the guest's numbers read as
the display's, away from the picture it belonged over. It is placed at the picture's scale
now, where its frame is on the guest's screen, and keeps its size. In a guest handed the
landscape screen its frame is in the upright one: with no controller it is kept upright
there, and with one it is laid level, its middle where the upright screen has it.

**A window that reaches beyond the screen** and begins above it, or left of it, shows what
the app put on the screen. A game of iPhone OS 2 makes its window 500 points tall, 10
points up, gives its view the same frame in it, and draws in the lower 480. Such a window
is given the screen's size like every other, and with its view then 10 points above the
window's corner the picture lost 10 points at one end and showed as many of nothing at the
other. So the window's bounds begin where the screen's corner was in it
(`GuestTransition.screensCorner`), which shows what `fw_window_frame.m` shows on the
device for a frame given by `-setFrame:`, until the app frames its window again. Not a
window with a controller's view in it, which UIKit lays out by the window's bounds, nor one
of a guest handed the landscape screen.

One answer of iOS 9 is not followed. To an app linked against iOS 4.3 it gives a window
made by `-initWithFrame:`, small or larger than the screen, the whole screen, and the app's
frame only from a `-setFrame:` later. The systems those apps were written for made it the
one that was asked.

`check_a_window_the_app_turned_is_where_the_device_has_it` does the same things to a
window under each fit and to a view with none, and compares;
`check_a_window_is_placed_where_the_guest_put_it` runs the launcher's placement. The
switch is `IOS32_WINDOW_TURN=0` (docs/debugging.md).

## A guess is turned as its view goes into its window

An app of before iOS 6 that names its landscape by the older
`UIInterfaceOrientation` alone has not said that it was turned: its
controller has. The launcher asks the controller at the settle after the
launch and gives an app it accepts for the landscape screen. UIKit asked it
inside `-[UIWindow addSubview:]`, and an app counts on the answer on the next
line: it puts a 480x320 view, flexible in width and height, into a
controller's view that is 480x320 by then. Into an upright 320x480 one, which
the settle then makes 480x320, that view is resized once more than it was on
a device, by 160 points out and 160 down, and is 640x160.

So the controller is asked as its view goes into the window
(`onGuestControllerViewInItsWindow`, `core/host/guest_runtime.mm`), and one
that accepts the landscape is turned there: the callbacks, the bounds the
long side across, a quarter rotation. One that refuses the landscape its plist
names and accepts the other alone is turned to the other, and the host with
it. The window and `UIScreen` stay upright, which the app may still read; the
settle asks as before, gives the app the landscape screen, and
`undoEraTurns` takes the rotation off and leaves the bounds. For a view that
draws with GL the question is put as its window is shown, and the rotation
taken off there; it too is turned as it goes in, as an iPhone 5 turned it
(`tools/devprobe/cases/fw_turned_window.m`, under a plist with the older key).
A game that reads its view's height between the two sends, to turn its touches
the right way up, had 1024 for 768 and every touch 120 points off its button.

The turned view is laid out inside the turn, after `-willRotate` and before
`-willAnimateRotation`, as on the iPhone 5 (`tools/devprobe/cases/fw_shown_layout.m`):
once, at 568x320 under the quarter turn, and nothing later in the launch lays it out
again. Here it was laid out after the launch. An app drops its surface in
`-layoutSubviews` and makes it anew for its next frame, so all it drew and measured
until then was for the upright one. The rest of its window is laid out with it, what has
not been before: on the iPhone 5 a view that lay in the window beside the controller's
had its `-layoutSubviews` there too, whether the window was on the screen yet or not,
and a view of another window did not (`tools/devprobe/cases/fw_view_given.m`). A game's
GL view lay in its nib's window. It loads its pictures before its launch returns, each
scaled by a division by the size that view learns in its `-layoutSubviews`, and was given
no size: every picture's place was infinite, and what was left on the screen was eggs over
a plain brown ground. Two things still differ. A root given to its window
before the window is shown hears of its turn after `-makeKeyAndVisible` and not inside
it, and the view is laid out a second time, level, as its window is laid across.

An app that is given the upright screen for good is turned there too, whether
or not its controller's view draws with GL yet, and so is one whose main nib of
a window and a GL view gave it that screen: the nib says which screen the app
has, and nothing of a controller it makes as it launches. One such game takes
its GL view out of the window on the next lines, turned by hand and placed by
the landscape shape, and puts it into the controller's view. That view was
upright until the settle, which resized both, and a 1029x768 picture came out
1285x512.

A controller turned there is told of that turn once. The host's own window is
turned some frames later, and today's UIKit then calls the controller again with
the orientation it is in: a view that draws with GL is still its window's first,
and an iPhone 5 made one `will` and one `did` of it. The second three calls are
kept from it (`isATurnToldAlready`, `m32run --turn-echo`;
`IOS32_TURN_TOLD_TWICE=1` lets them through), until it has been told of another
orientation.

`IOS32_TURN_AS_SHOWN=0` (docs/debugging.md) leaves the turn to the settle, and
`m32run --shown-turns` says which apps are asked when.

## An app that draws upright into its turned view

A game whose controller takes LandscapeRight alone, and whose Info.plist names it, sets
its viewport once, 640x960, with a quarter turn in its projection, before its view is
turned and its surface made anew. Drawn into the 960x640 one, its picture lay on its side
and was cut. The turn notes the shape it took from every GL view that fills the turned one
(`noteTheUprightShape`), and the renderer, which gives a view that no controller owns its
old shape back where the app goes on drawing for that (`watchTheTurn`), does so here as
well: for a viewport that is the upright surface to the pixel, thirty frames in a row, and
for nothing else, since this turn is the one the app asked for.

The view can be out of its window by then. A game puts its GL view in, draws a frame and
shows its map in the place of it; half a second later the view is in nothing that it could
be turned in. What was noted stays, and the view is looked at again from the next frame on
(`undoTheTurn`), so that it has its shape once it is back. It was taken for done before, and
the game was played on its side.

Such an app turns its touches itself too, by the window's points, and its window was the
upright one. So `-locationInView:` and `-previousLocationInView:` of the window, or of nil,
are answered in that view's points, which are the same (`viewATouchIsAskedOf` in
`left_upright.mm`); a touch asked of any other view is UIKit's to answer. Without it the
press on a page's "Yes" was a point of another part of the page. Built against iOS 8 or
later an app had a window that was level itself, and is answered as UIKit has it.

It is for that view alone. On an iPhone 5 every point of a page is in the upright window's
points once it is taken to the window or to nil, for an app built before iOS 8
(`fw.window.points` in tools/devprobe), but the screen is upright for it as well. Here a
turned app is told a landscape screen and has a landscape window, and one that asks for its
touches of nil and goes by the screen's shape finds each press where it was made.

## An upright page over a landscape game

A publisher's network page was made for the upright phone. A landscape game of the
publisher's puts it into its own window with `-addSubview:`, 320x480 at the window's
corner, sets the status bar upright, and says nothing more as it takes the page out. On
an iPhone 5 the bar turned nothing (`fw.bar.page` in tools/devprobe, for an app built
before iOS 6): the window was upright all along, the game's view stayed turned inside it,
its controller heard nothing and still answered its landscape, and the page stood upright
over it. The person turned the phone to read it, and back.

Here the game's window lies the long side across, and the host turns with the bar's word.
The page hung off the window's lower edge, and once it had gone the game was a strip
across an upright screen for good. So while such a page is up the window is what it was
then (`layUnderPages` in ios32/GuestChrome.swift): upright, with the game's view turned
inside it at its own size, so that nothing of the game's is laid out again. When the page
has gone the window lies across again, the host is turned back to the landscape it was in
(`HostFollow.turnBackAfterAPage`), and the game is told that one again; its controllers,
which stood there all along, hear nothing. The one difference to the phone is that
`-statusBarOrientation` is the landscape again then, where the phone's stayed upright.

Such a page is a view straight in the window: seen, level, at the window's left edge, as
wide as the upright screen and too tall for the landscape one. An app that sets the bar
upright without one is left as it was, and so is one that sets its landscape again itself.

## What already has the landscape shape as the view it is in is turned

A view the turn waits for longer than on a device has had things put into it
in the meantime, and those have the landscape shape already: by the numbers
they were made with, 480x320 written out, or by those of the landscape
window. Flexible in width and height, such a view was resized with the one it
is in, as much again -- a game's 1024x768 GL view was 1280x512, its picture
cut off both ways. So where the launcher or the bridge gives an upright view
the landscape shape, a view straight in it that has that shape, and no turn
of its own, keeps it (`resizeKeepingWhatFits`,
`core/src/bridge/objc_bridge/run_loop_chrome.mm`): its autoresizing mask is
taken off for the one resize and given back, and it follows its superview
from there on. The log says "kept a guest's ... at ...".

The other way about, a guest window that is upright gives its shape to a
landscape view in it that nobody turned (`turnToTheWindow`,
`ios32/GuestChrome.swift`). A view inside a controller's upright one that
UIKit would have turned is no such view: the controller's is turned at the
next settle, and what is in it is the long side across by then as the guest
made it. Made 320x480 in between, a game's 480x320 picture was squeezed into
two thirds of the screen's width, its lower third cut off
(`isInsideAViewStillToBeTurned`).

An app whose GL view lies straight in the window, beside a controller with
nothing to show, turns its own world and is given an upright screen
(`guestGLViewBesideTheController`) -- where its plist names a landscape. One that
names none is turned for its controller like any other, and the GL view stays where
it was on the glass: see "An app that names no orientation" below. A controller whose
own view draws with GL has something to show: the main nib of one game holds an EAGLView it never
makes a surface for, under its controller's. A GL view in front of the
controller's is the one that counts whatever that one has: a game puts its
controllers' pages into the window and brings its GL view to the front of them.

## A view taken out of its superview

UIKit retains and autoreleases a view that `-removeFromSuperview` takes out, so
one the guest releases next is deallocated when the pool is drained and not at
that `-release`. The iPhone 5's iOS 9 does it for every kind of view and
whatever SDK the app was built against, 3.1 and 4.3 among them (`fw.ends.*`,
tools/devprobe), and so does today's.

The systems an app of before iOS 5 was made on cannot have. A game built
against 4.2 keeps its one loading view in a variable, which that view's
`-dealloc` sets to nil without asking whose it is. It shows a second one by
taking the first out, releasing it and storing the new one: with the first
deallocated a turn later the variable is nil by the time the game takes the
second down, so that nothing is, and a clear view with a spinner lies over the
title screen and takes every touch.

This is iOS 9 breaking an app of the time, which is not followed. For a guest
built against an SDK before 5.0, or one that names none, the send is made
inside a pool of its own with one count of the bridge's on the view
(`GuestTakesViewDown`, `aViewTakenDownGoesAtItsRelease`). The pool is drained
as the send returns, and the count is let go there: what is left is the
guest's, and its last `-release` deallocates the view. A view nothing else
holds by then was its superview's alone. The systems of the time freed it
inside the send; here the count is autoreleased and the view lives to the
guest's pool, as on iOS 9, so that a guest that still names it finds it. A
guest built against 5.0 or later is answered as iOS 9 answers it.
`IOS32_TAKEN_DOWN_AT_ONCE=0` does that for every guest.

Not mirrored: a view controller released after its view was taken out is gone
at that release on the iPhone 5 for an app built against 3.1 or 4.3 and a turn
of the run loop later for one built against 9.0; here it is a turn later for
all of them.

## A view its guest laid out on its side

A controller of an app from SDK 2.0 can accept the landscape its plist names
and mean its view to stay upright: UIKit of iPhone OS 2.1 and earlier turned
no view for `UIInterfaceOrientation`, and an app that starts in landscape
there turns its own content. An iPhone 5 on iOS 9 turns the view of any app
of before iOS 6 whose controller says yes, whichever SDK it names, so asking
the controller cannot tell the two apart. What can is the view: where the
guest has given every subview the same quarter turn by hand, the view is one
it draws its landscape into on its side, and in a view UIKit turned they
would have been on their side on every device. Such an app keeps the upright
screen and its window is turned (`guestViewRefusingTheTurn`,
`subviewsAreLaidOnTheirSide`). `IOS32_LAID_BY_HAND=0` turns it as iOS 9 does.

A subview that lies across the upright view, wider than that is, says the
opposite. A launch picture is drawn upright, 320x568, and a landscape game that
covers its first frames with its own turns the picture back by a quarter: it
fits only the view UIKit turned. One of those is enough, and the view is turned.

So does a turn the other way, back from the landscape the app is told and not
round for it. A picture book's pages can be drawn on their side in its image
files, and the view that holds them turned anticlockwise under LandscapeRight:
they are level only in the view UIKit turned clockwise. A page that goes into the
controller's view later keeps that turn too (`overlayTurnInItsWindow`); before,
any quarter turn that filled the window was taken for one too many.

And what says of a controller's view that it stood upright says it of a presented
one. UIKit put a controller up in portrait whose
`-shouldAutorotateToInterfaceOrientation:` was `UIViewController`'s own. Such a
controller is otherwise left level (`standAPortraitModalUpright`), for most apps
never thought about it; one that turned everything in the view by hand did.

## A plain controller turned nothing

Before iOS 6 UIKit turned a controller's view only where the controller
accepted the orientation, and `UIViewController`'s own
`-shouldAutorotateToInterfaceOrientation:` accepted portrait alone. A
landscape app whose interface hung from a controller of that class itself
had its view upright in its upright window, as one with no controller at
all did, and drew its landscape world a quarter round inside it.

Two questions decide whether a guest built before iOS 8 that the boot put
on the landscape screen, for a plist that names landscape alone, turns its
own world after all: the main nib's, as it is read and before its windows
are shown (`mainNibIsAWindowNobodyTurned`: a window and a GL view, and no
view controller), and the settle's (`+reconsiderGuestRotationWithTurnedFurniture:`,
whose arm for no controller asks whether GL is drawn in the window). Both
took any controller for one UIKit may have turned. A landscape game of
iOS 4 can have a main nib of a window, two plain `UIViewController`s and its
EAGLView, the view of one of them, set a 320x480 viewport, draw its menu a
quarter round in it, and turn its own UIKit panels a quarter as it makes
them. Kept on the landscape screen, such a game's view was laid 480x320 and
the 320x480 viewport put the menu on its side in a square at the left of
the picture, its top 160 points cut off, and a press was read 160 points
from what was drawn under it.

A controller of the framework's own class, in a guest built before iOS 6,
is no controller to either question now (`aControllerUIKitNeverTurned` in
`call_guest.mm`). The nib's question passes over it wherever it is -- a
top-level object, the window's root, behind a view -- and looks for the GL
view in a plain root's view as well, which UIKit puts into the window only
when the window is shown. The settle's takes a plain root as no root for
the GL test and takes its refusal as the one of its day, not today's UIKit's.
Such an app is given the upright screen, its view is 320x480 in an upright
window the launcher turns, and a press reaches what is drawn under it
through the window's transform. A controller of a class of the guest's, a
container of UIKit's, and every controller of a guest built since iOS 6 are
what they were, but for one: a controller of the guest's that answers no to
both landscapes left its view upright as well. On an iPhone 5 UIKit asked such
a controller for all four orientations as its view went into the window, had
four refusals, turned nothing and left the status bar portrait
(`tools/devprobe/cases/fw_turned_window.m`). So where the app draws with GL,
never says it is landscape, and nothing else tells it apart, the settle asks
the root controller for both landscapes, once (`refusesBothLandscapes`), and
two refusals give the app the upright screen too.

Nor did UIKit turn the view of a controller that was only allocated. An app could
leave out the initialiser, or write an `-init` that never reached UIKit's, and have
a controller that worked. On the iPhone 5 such a controller, linked against 4.3, is
asked for an orientation once, and whatever it says its view stays upright in the
window: put in with `-addSubview:`, given to the window as its root, or as the page
of a navigation controller, which is then not turned either (`fw.turned.raw.*`,
beside `fw.turned.given.*`, whose controller is initialised). A game over such a
controller drew its landscape a quarter round itself. Today's UIKit raises for one,
so the bridge gives it the initialiser it lacks before it reaches UIKit
(`hostInitIfRaw`), and remembers it (`only_allocated_`): when UIKit or this side
asks it, the guest's method runs and its yes to anything but portrait is told as a
no, which makes it a controller that refuses both landscapes, above. Its yes was
taken, and three such games were drawn on their side. An initialiser the guest sends
it later ends that. What is not followed: a navigation controller around such a
page is laid out on the landscape screen where the plist starts the app there, and
in an app linked since iOS 6 the view of such a root, left upright on the device,
is turned with the window.

A refusal of one landscape is not that. UIKit asked such a controller for
LandscapeLeft and then for LandscapeRight, whatever the plist named and in
whatever order, and turned its view and the bar to the first it accepted
(`fw.turned.only3.gl`). A game whose plist names LandscapeLeft first over a
controller that accepts LandscapeRight alone was told of no turn here, drew its
menu upright and had it laid on its side. And the turn was made inside
`-addSubview:`, the window upright still and not shown: the same game hears the
device's orientation, reads its controller's view and makes its surface by it
before it shows its window, and with the view turned only as the window was
shown its landscape menu was drawn into a surface of 640x960. So the first
controller of an app on the landscape screen, linked before iOS 6, is asked as
its view goes into the window
(`turnTheFirstControllerOfTheLandscapeScreen` in `guest_runtime.mm`): the host
is turned to the other landscape where that is the one it accepts, and a view
that draws with GL is turned there and then, in the upright window, unless the
controller accepts portrait too, whose view went in upright on the device. The
window's own turn, as it is shown, takes the quarter rotation off again. An app that was
given the landscape screen after its launch has had its first controller, and what goes
into a window later, such as a library's page, is left to the turns of its own.

Such an app can stand upright all the same. It sets the status bar to portrait itself
before its first controller's view goes in, or its plist names nothing and the shape of
its own nib gave it the landscape screen. The bar said no more on the iPhone 5 than where
the asking began (`fw.asked.said`): the controller was asked for portrait, which it
refused, and then for the landscapes, its view was turned to the one it took, and the bar
went there over the app's own word. So the controller is asked in that order here, and the
host is turned to what it takes. Before, the host stayed upright, and the game's landscape
picture lay small across the middle of it.

That turn set the view's size and transform outright, whatever the app had
given them: on the iPhone 5 a view of 1136x640 with a quarter turn of its app's
on it, or none, one of a fifth of the screen and one drawn twice as large all
came out of `-addSubview:` as an untouched one did (`fw.turned.own.*`). A game
with a nib in pixels for every phone loads its GL view 960x640, turns it by
hand, and draws 960x640 pixels into what it is afterwards, 480x320 at two
pixels a point. So such a view is made the window's own there, level
(`aFirstViewIsSetOutright`), before the turn above is made, whichever key of the
plist named the landscape, and a root controller's as well as one put straight
into the window.

An app that names no orientation, or all four, or portraits alone in
`UISupportedInterfaceOrientations`, began upright, and UIKit asked
its first controller for that. One that refused was asked for the landscapes,
LandscapeLeft first, and its view was turned to the first it took there and
then, with the device upright (`fw.turned.only3.gl` and `.only4.gl` of a bundle
that names all four, or nothing; `fw.asked.shown` of one that names portrait). A GL
view that lay in the window beside the controller's changed nothing in that
(`fw.asked.gl`). The same is done here
(`aViewIsTurnedUnlessItTakesPortrait`): the guest is told that landscape from
then on, and the settle that holds such an app sideways gives it the screen.
Turned only as the window was shown, the view of a game that makes its GL view
on the line after `-addSubview:`, of that view's size, was 768x1024 still; its
surface was made again as it was laid out, by an engine that leaves no
framebuffer bound when it does that, and one picture squeezed out of shape was
all the game ever showed.

A navigation or a tab bar controller of UIKit's own is asked and turned the same
way, by its page's answer (`theGuestAnswersForItsTurn`). On an iPhone 5
(`fw.holder.in.*`, `tools/devprobe/cases/fw_holder_goes_in.m`) its view was 568x320
under the turn, and the bar and both controllers said the landscape, as
`-addSubview:` came back. The navigation controller's page was loaded inside the
turn, by when the bar said so too. Left upright until the settle, an iPad game of
iPhone OS 3.2 told its score library, on the next line, that the bar was upright;
the library set the bar to a landscape for its dialogue and back to what it had
been told, and the game stood on its side in an upright screen for its first run.

The page hears of the turn once, by what the container hands on to it
(`notePagesTold`). It heard of it three times: from the container, from the
launcher by itself, and from today's UIKit as the host's window followed.

A level view of the landscape's own size got the turn alone
(`fw.turned.own.across`). On the landscape screen it fits the window as that is
laid across, and is left. In a window the launcher turns as a whole, for an app
that turns its own world, it is turned as an upright one is
(`aLevelViewLiesAcross`): a game with a GL view of its window's own puts its
scoreboard over it, a controller's view of 1024x768 out of a nib, and that lay
on its side with a quarter of it off the screen. The iPhone 5 turns such a view,
of either shape, only while the app is launching: put in half a second later it
is asked for and left level, beside another view or alone (`fw.turned.own.late`,
`.after`, `.upafter`). That is not followed. The game was made with the SDK of
iPhone OS 3.2, whose UIKit cannot be asked any more, and nobody would have
shipped that page as iOS 9 shows it.

`IOS32_FIRST_VIEW_OUTRIGHT=0` leaves all of these as the app made them, and
`m32run --first-view` answers the rules.

That a plain controller's
game reads upright and full is yet to be seen on a simulator. `IOS32_PLAIN_CONTROLLER_UPRIGHT=0` (docs/debugging.md) counts
every controller as before, `m32run --never-turned` answers the rule, and
`check_a_plain_controller_turned_nothing_before_ios_6` runs the nib's
question, cut from the bridge, on Mac Catalyst's UIKit.

## A window nobody framed

A window made with `-init`, or held by a nib without a frame, comes up at the
display's size, which is none the guest was told of. It is given the told
screen's size as it is adopted, and an empty ground. A nib may have connected
its root controller by then, whose view UIKit has put in at the display's size
within two views of its own, and the window's new size does not reach them
while it is on no scene; so they are laid with it (`layRootWithItsWindow`). A
game's GL view was left 874x402 in a window of 480x320 without that, and most
of its picture was off the screen.

## A window that is given a root later

An app of before iOS 4 kept its views straight in its window, and many that were
taught `-setRootViewController:` afterwards still do, and give the window a root
only when they first need one. On an iPhone 5 that changes neither the window
nor any view in it (`tools/devprobe/cases/fw_root_later.m`, `fw.root.*`).
Today's UIKit turns the window to the orientation the new controller asks for
inside that send, where the scene is not in it yet: the window's sides are
exchanged and its views are resized by their masks. The launcher gives the
window its size back a moment later, and holds the views that carry a transform
while it does, since a mask says nothing about where a turned view goes. So what
UIKit had done to those was kept. A tablet game draws a surface of 576x768 in a
view scaled by a third to fill the window, and gives the window a root as it
first hears the device's orientation: its view came out 768x576, and the upright
picture was squeezed into it with its top cut off.

Such views are held through the send as well (`HeldTurnedViews` in
`run_loop_chrome.mm`; `holdingItsTurnedViews` where the launcher gives the
window a root itself). `IOS32_ROOT_HOLDS_VIEWS=0` leaves them to UIKit.

So are they as UIKit turns the window with the host, which it does to every window
of the scene by a `-setFrame:` of its own (`holdTheTurnedViewsOf`). A game that draws
its landscape across the upright screen says a landscape of the status bar when a
social library shows its dashboard, the library's view being at 480x320 under a
quarter turn in the game's window; the host turned, and the dashboard came out
320x480 and a third off the screen. A `-setFrame:` the app sends its window itself
resizes what is in it as it always did.

The root controller's own view is UIKit's to size, by its frame, and under a quarter turn
the frame is the bounds transposed. A view the bridge had turned in an upright window came
out of the launcher's laying that window across with its sides exchanged, was not known
again as the one to be levelled (`undoEraTurns` goes by the size), and stayed on its side.
It is held through that resize too (`turnedForTheUprightWindow`), and through UIKit's.

A game may set the bar to a landscape itself, and not the one its controller was turned
for. On an iPhone 5 (`fw.bar.otherway.*`, `tools/devprobe/cases/fw_bar_other_way.m`) a
controller that takes both was turned to LandscapeLeft as its view went into the window,
and the bar set to LandscapeRight after that changed the bar's answer and nothing else.
Such a game's window is turned here as a whole, back for the turn its view has, and is
upright inside. As the launcher made the controller the window's root, UIKit gave the
window the landscape shape in passing, and the view came out 320x480 under its turn: no
longer a view that fills the window, so the window was turned for the bar's landscape, and
the picture was squeezed to two thirds and upside down.

The launcher gives a window it has laid across its root the same way, a moment
after the launch, and the window can be upright again until the launcher's next
look at the windows while the host's turn is on its way. A controller told of its
landscape just then had its view turned a quarter, as in the upright window of
its day, and the window was laid across around the turned view: a game's picture
lay on its side in three quarters of the window, one launch in a few. So the
window is laid across again before the view is measured (`layAcrossAgain`).

## A bar the app asked to be seen through

A navigation controller's page begins below its bar when the bar is opaque and
behind it when it is seen through. The launcher gives a guest's bars a look of its
own, `GuestTransition.settleGuestBars`, and used to make every one opaque: a page
of iPhone OS 3 under a black translucent bar was pushed down by the bar's height
and cut at the foot. For apps built against iOS 7 it then put every page behind
its bar, the ones that had asked for an opaque bar too.

An iPhone 5 of iOS 9 answers by the SDK the app was built against
(`fw.seethrough.*`, `tools/devprobe/cases/fw_see_through_bar.m`, for 3.1, 4.3 and
7.0):

- before iOS 7 a bar is opaque unless it has the style BlackTranslucent (2) or was
  told `translucent = YES`. The last word stands, but a style of 0 or 1 takes back
  only what a style said, not a YES. A background picture says nothing, clear pixels
  or not. The toolbar of a navigation controller ends the page above it whatever its
  style.
- from iOS 7 a bar is seen through unless it was told `translucent = NO`, or wears a
  background picture without a clear pixel. A style is a colour. The toolbar is as
  the bar.

What the app said is therefore taken as it is sent (`noteABarsWord`) and kept on
the bar's layer, because what a bar answers later is what the launcher wrote on
it. A bar out of a nib was told by UIKit, and is read once, before the launcher has
touched it. `barWordAfter` and `barIsSeenThroughFor` are the rule, and
`barIsSeenThrough` is what `settleGuestBars` gives the bar as its `translucent`.
The look is another matter: the bars of a later app stay opaque to the eye, with
the page behind them.

A table behind a bar has its rows moved down here by the safe area, which
`-contentInset` does not show, where the device's answered 64 or 44.

### The colour of an old bar

`tintColor` was the bar's own colour until iOS 7 made it the colour of what is
written on it. For an app built before then an iPhone 5 of iOS 9 still draws the
bar so, title and items in white (`fw.barcolours.*`,
`tools/devprobe/cases/fw_bar_colours.m`):

| the app gave | on the device | here |
| --- | --- | --- |
| a tint | from a light shade of it at the top to itself at the foot, whatever its alpha | the tint, flat, at full strength |
| style 1 | near black | black |
| style 2 | the black, over the page at six tenths | the same |
| `translucent` as well | the colour at nine tenths and over | nine tenths |
| a background picture | the picture | the picture |
| nothing | blue-grey, with white text | white, with black text |
| `backgroundColor` | nothing | nothing |

A bar the app gave nothing is a choice of the launcher's and not the device's, and so
is leaving out the shading of the time.

The tint is read off the bar, where a nib and an appearance proxy leave it too
(`eraTint`), and is told from one inherited from the view around it. A window nobody
gave a tint answers none, and what is right in one has the system's blue, which is no
colour of the app's. The items are
given white, and give it back when the bar is no longer such a one. An app
that gave the tint an alpha of 0, by leaving out the last number, had a bar of the
right colour on the device; UIKit took the 0 for the items as well here, and drew
their buttons blank.

Since iOS 26 a toolbar draws no background of any appearance: its items float over
the page. Its colour or its picture is put on a view of this side's, the first of the
parts it is told of (`standOnItsGround`; "The parts of a control"), but not where the app had cleared the bar to stand two
buttons at the end of a navigation bar: with a `-drawRect:` that draws nothing, or a
style of -1, which a toolbar answers as 7.

The launcher gives all this to the bars in the guest's windows, and looks when a bar is
made or dressed. A game makes the page for its web pages as it starts and puts it into
the window when it is wanted: its bar was in no window at the one moment and not looked
at in the other, and five buttons lay on the game. So it looks also as a bar comes into
one of the guest's windows (`installTheLookOfALaterBar`).

### The colour of a segmented control

Since iOS 13 the chosen segment is a white plate and the words are black, whatever
tint the app gives. An app with labels of its own over the words, which were white on
the dark plate its tint had made, showed nothing in the segment that was chosen. What
an iPhone 5 of iOS 9 draws (`fw.segcolour.*`,
`tools/devprobe/cases/fw_segment_colour.m`):

| the app | on the device | here |
| --- | --- | --- |
| before iOS 7, styles 2 and 3, a tint | the tint for the ground, in shades, darker where it is chosen; white words | the tint, flat, at two thirds where it is chosen |
| ... and the tint is white | grey words | the same, white on the plate |
| ... none, in a bar with one | the bar's | the same |
| ... none, in a black bar | black, a dark grey plate, grey words and a white one | the same |
| ... none at all | blue-grey | as today's UIKit has it |
| before iOS 7, the other styles | light grey and a blue plate, whatever the tint | as today's UIKit has it |
| since iOS 7, a tint, its own or passed on to it | the chosen segment filled, its word cut out of it; the others clear, a line around them, their words in the tint | a plate of the tint with a white or a black word, the others' words in the tint, no line |
| words with attributes of the app's | as it gave them | the same |
| ... with a colour, and no tint | on the blue plate of the time | on the plate, and the ground, of the time |
| with a picture for its ground | the picture | the picture |

The colours go into what UIKit has for them: the plate's own tint, the background
colour and the words' attributes (`Ios32ColourTheSegments`), and the app is told what
it gave itself of the last two. The style is kept for it, which today's UIKit answers
as 5 whatever it was given; a nib has it under `UISegmentedControlStyle`. Since
iOS 26 a control in a bar is of glass and its plate takes no colour: the chosen word
is in the tint there too.

### The safe area of a controller put up later

UIKit hands a controller that is no child of another's the insets of the scene,
whatever its window's place in it: 62 points at the top of a phone with a sensor
housing. The launcher has already placed the window below that, and took the insets
back from the root it met at the launch only. The bar of a navigation controller
that came later stood 62 points down its window, and its page below that. So every
settle looks for controllers that have them still: the root of a new window, the
next screen's, and one whose view the app added to a view
(`takeBackTheSafeArea(ofNewOnesAmong:in:)`). A presented one is
`keepControllerOutOfTheSafeArea`'s.

That one measures a controller whenever the app asks for its `-view`, and only
while the view is in a window. Out of one UIKit works no insets out: the view
goes on answering what it last had, whatever is taken off since. An app of 2008
that flips between two navigation controllers asks for the hidden one's view a few
times each way, and the bar stood lower with every flip. On an iPhone 5 it stands
where it stood before (`fw.flip.*`).

What was taken back is right for as long as the scene hands the controller the same.
An app that sets its status bar to landscape turns the host, and a controller that was
handed 62 points at the top is handed none there. UIKit tells it when it next lays it
out, and it is measured again by whoever took the insets back: the launcher, by what it
noted (`safeAreaCancelled`), and the bridge likewise, for a controller whose `-view` the
app had asked for (`measureTheSafeAreaAfresh`). The launcher alone looked at one that is
not presented, and passes over what it did not take off itself; the page a social library
pushed after the turn lay 62 points down its view, with its last button cut off
(`fw.inset.pushed`, `tools/devprobe/cases/fw_inset_after_turn.m`).

### The page under a navigation bar

On an iPhone 5 the bar is 44 points high and its page begins where it ends: at 64 under
a status bar and at 44 without one, for an app linked against an SDK before 7.0, and for
a later one whose bar is opaque (`fw.bar.page.*`, `tools/devprobe/cases/fw_bar_page.m`,
`tests/data/bar_page_iphone5_ios9.txt`). A bar the page is seen through has the page
behind it.

The bar of iOS 26 and later is 54 points high and begins ten points down its
controller's view, or at the top inset where that is more. UIKit puts the page at the
inset and the bar's height together. A guest's inset is 0 here, so the page began at 54,
with its first ten points behind the bar's foot, and what an app had at the top of a page
was cut.

A guest's navigation controller is given those ten points as an inset of its own as it is
made (`installThePlaceOfABarsPage`): the bar stays where it is, and the page begins at 64,
where the bar ends. It goes while the bar is hidden, since a page without a bar begins at
the inset. A controller of the system's own making is left alone. How far down the bar
stands is read off a navigation controller nobody has touched, and up to iOS 18, where that
is 0, nothing is given. Whoever takes the scene's insets back leaves this one:
`keepControllerOutOfTheSafeArea` for a presented controller, whose bar stood twenty points
down with its page at 74, and `takeBackTheSafeArea`.

An app that hides the status bar has its bar and page at the same places, twenty points
lower than the phone's: a bar of today's does not stand any higher.

What the scene hands a controller is not the same for as long as it is there. UIKit asks a
controller about the status bar once its view is in the window, and one that hides it is
handed no inset at the top from then on. What had been taken back before that was then
taken off nothing, and the first row of a table without a bar stood 62 points down; and a
controller presented while the bar was hidden was handed the inset after the one look the
bridge had, and its bar stood at 72. UIKit says when it changes
(`-viewSafeAreaInsetsDidChange`), and the inset is measured afresh then
(`installTheWatchOnTheSafeArea`, `measureTheSafeAreaAfresh`). A presented controller can
be told before its view is in the window and is not told again, so it is looked at as it
appears too (`-viewIsAppearing:`): of 24 presented one after another, two in three had
their bar at 72. And a view that is being covered goes on naming its old insets for a
while after they were taken back, which is no reason to take them back again
(`SafeAreaCancelled.before`).

### The toolbar at the foot of a page

A navigation controller's toolbar is 44 points high on an iPhone 5 and lies in the
controller's view, at its foot or right above the tabs. The page ends where it begins, or
goes on behind a bar it is seen through. Items with no flexible space among them stand from
the left. Shown or hidden with an animation it comes up from below, and with a page that
hides it (`hidesBottomBarWhenPushed`) it goes to the left; once hidden it is in no view
(`fw.foot.*`, `tools/devprobe/cases/fw_nav_toolbar.m`).

Since iOS 26 the controller's `toolbar` is in no view at all. UIKit draws the page's items
in a container of its own, 28 points up from the foot and in the middle, on no ground, and
ends the page where the bar would have begun: the items covered the page's last rows, and
below them was nothing.

UIKit does that for the items it knows a page has, and for nothing else. So a page of an
app's keeps them on this side (`itemsForTheFootOf`, also for one out of a nib, which is given
them without a send), and the controller's own toolbar is put where the phone had it and
given them (`foot_bars.mm`). Everything else goes on being UIKit's: the page's end, the flag,
the page that hides the bar. A page that goes on behind its bar is given the bar's height as
an inset of its own. A bar the app has taken out of the view, or has put into another, is left
where it is, and a controller of the system's own making is left alone. Up to iOS 18, where
the bar still stands in the controller's view, nothing of this is done.

Two things of the bar say where UIKit ends the page. The one is what `-sizeThatFits:` answers.
The device's is the screen across and 44 points high, or 32 on a phone on its side, whatever
it is asked with (`fw.foot.sizes`, `fw.foot.across.*`); today's is 48 high and as wide as it is
asked for. An app's toolbar answers the device's (`whatAnEraToolbarFits`), and up to iOS 18 one
that is in no view does, since UIKit stands a controller's by it. The other is whether the bar
reaches the safe area below it, which over tabs begins where they do: UIKit then takes that
area off the page a second time, and the page was 83 points short. So a bar over the tabs stands
a millionth of a point above them, which no app can tell.

Any toolbar of an app's, this one or one it made, has its items from the left again: where
no space among them grows, UIKit is given one after the last, and `-items` leaves it out
(`toolbar_items.mm`). Without it UIKit of iOS 16 put two items at the two ends, and drew a single
view of 30 points out to 288. An item does not say that it is such a space but to an
archive, so it is asked to write itself into one.

### A view given to a bar

An item can be a view of the app's, and so can a navigation item's title. On an iPhone 5
such a view has the size the app gave it, in either bar, whatever it is and whatever it
would fit; framed anew while it is shown it has the new one, and after the app's own
`-sizeToFit` what that made it (`fw.itemview.*`, `tools/devprobe/cases/fw_bar_item_views.m`).
It stands in the middle of the bar's height and goes over its edges where it is higher.

UIKit up to iOS 18 keeps the view's width, and takes its height for the least there may be.
Since iOS 26 it asks the view what it would fit, by
`-systemLayoutSizeFittingSize:withHorizontalFittingPriority:verticalFittingPriority:`, and the
answer is the size: a button framed 50x30 became the 24x18 of its picture, an empty one
30x34, and a text field was five points wide. So there a view of the app's in that place
answers with the size it has (`bar_views.mm`). No app that knew the method was built for such
a bar, and a view it laid out by constraints is left to them. A navigation bar makes no view
but the title higher than itself, which an iPhone 5 does.

A space beside such a view. An app of iOS 7 put one of less than nothing before a button at
the end of a navigation bar, to bring it nearer: on an iPhone 5 a view 16 points in stands 6
in after one of -10, and 26 after one of 10, and between two views a space of 10 makes the 8
there are 10 (`fw.navrow.*`, `tools/devprobe/cases/fw_nav_bar_row.m`). UIKit of iOS 26 brings
nothing nearer. A space is a thing of the bar's to it as a button is, 8 points wide at the
least, and where the ground of a view beside it is hidden, as it is here, it stands 12 from
that besides. The view stood 36 points in, two with 10 between them stood 34 apart, and a title
between two such ends was cut or not there at all. A space whose own ground is hidden is
nothing: the view stands 16 in, and two stand 12 apart. So the launcher hides it where that is
nearer to what the space says (`GuestTransition.settleSpaces`).

### A full toolbar

An iPhone 5 puts nothing of a toolbar's away. Its items begin 12 points from the end, or 16
in an app linked against iOS 7 or later, and stand 10 apart, and what is left over or
wanting is shared out among the spaces that grow: eight buttons of 50 points lie nine over
one another, in a bar of 320 (`fw.crowd.*`, `tools/devprobe/cases/fw_crowded_toolbar.m`).
UIKit of iOS 26 has a ground round every item, 48 points wide at the least and 12 from the
next, and what does not fit goes behind a button of its own: a phone's bar has room for five
icons. A game's page of the web, with a house, two arrows, a circle and "Close", had lost two.

So an app's row that UIKit would not show whole is laid out on this side, by the phone's rule
(`bar_views.mm`). The app's views are the bar's own subviews there, as they were on the
phone, and a button with the same picture or words stands for each item UIKit would have
drawn, does what the item does, and changes as the app changes the item. Where the app gave
no colour it is white on a bar without a ground and as today's words are on any other. UIKit
is given no items, and the app's `-items` answers its own. A row of the app's views alone is always laid
out so: UIKit draws nothing in it. Any other row that fits is UIKit's, and looks as the bars
of today do, and one that fits only once the bar is wider is given back. How much UIKit takes
for a view, a picture and words was measured on iOS 27.3, and the numbers are in the source.

## A window the launcher gave a root

An app of before iOS 4 puts a controller's view straight into its window, and a
library lays its page over a game that way. Such a window has no root, and the
launcher makes the controller the root at its next look at the windows
(`GuestTransition.adoptGuestRoots`), since much of today's UIKit asks a window's
root. The app is to notice nothing of it. Two things showed.

What the controller hears. On an iPhone 5 it is told once that it appears and
once that it goes, whatever follows: the same controller made the root on the
next line, another window over it, the status bar said to be upright
(`fw.added.*`, `tools/devprobe/cases/fw_added_to_shown.m`, in bundles linked
against 3.1 to 7.0). UIKit moves the view into a holder of its own as a window
is given its root, and says all of it again. A score library makes a page's
contents in `-viewWillAppear:`: it made two panels, and the second stood over
the game once the first had been taken down. So the controllers in the window are
noted as it is given a root, by the launcher or by the app, and hear from then on
only what they have not heard, until UIKit says that one goes for another reason
(`controllersAreMoved`, `saidOfAMoveAlone`, `noteItGoes`).

Its view taken out and put back. An app shows a page of its own in the window's
place for a while: it takes the controller's view out and puts it in again. On an
iPhone 5 the controller and its page are told that they go and that they come, every
time, a window's root no less than another (`fw.putback.*`,
`tools/devprobe/cases/fw_taken_and_put_back.m`). Today's UIKit says neither of a
root's view, and a navigation controller that has not appeared tells its delegate of
no page that is pushed or popped. An app that hides its bar as the delegate was left
with the bar over its first page. So where UIKit says nothing the send itself does,
both ways (`GuestMovesARoot`).

When it ends. The window of the time held the view and not the controller, whose
end is the app's last release of it, there and then, with its view left where it
is (`fw.letgo.*`, `tools/devprobe/cases/fw_let_go_shown.m`). A page that fades
out and lets go of itself as the fade ends takes its view down in its `-dealloc`.
A window holds its root, so here it stayed, with its view, for as long as the
game ran. So at the end of a turn a root the launcher gave is looked at, and
where nobody but UIKit has a reference to it the window is without a root again
and the controller goes (`sweepRootsLetGo`). How many references are UIKit's is
measured, three on iOS 16 and two on iOS 27. A controller that is still there a
moment later was somebody's, and is left alone from then on. It goes at the end
of the turn and not inside the release, and one whose `-dealloc` takes its view
out is not told that it disappears. `IOS32_ADOPTED_ROOT_GOES=0` keeps every one.

## A window the app lets go of

An app that lets go of a window of its own means it to be gone. On an iPhone 5 it
is deallocated inside that release: a root controller nobody else holds goes with
it and is told nothing, one that somebody holds is told that it disappears, the
views go with the pool, and the application's `-windows` is without it
(`fw.window.end.*`, `tools/devprobe/cases/fw_window_end.m`). Here a window the
guest had shown was the launcher's as well, and UIKit's, to the end of the
session, with every controller in it. A score library keeps its main controller
for as long as the window lives and opens its page from the one it finds: opened
a second time, the page never came past its "Loading".

So the guest's last release takes the window from everything of this side's that
has it, and it goes there (`takeDownWindowLetGo`). One that a pool of the turn
still has goes at the end of the turn (`sweepWindowsLetGo`). One held after that
too, by UIKit or by a reference of the guest's this side does not see, is hidden
and its controllers told, and goes when it can; shown again, it is a window like
any other. `IOS32_RELEASED_WINDOW=0` leaves every one where it is.

## A later controller's view is left upright

UIKit of before iOS 6 turned one controller's view in a window. On an iPhone 5
(`tools/devprobe/cases/fw_second_controller.m`, in a bundle linked against
4.3), with the first controller's view turned to the landscape:

- a view put into the window beside it stays as `-loadView` made it, the
  application frame's size and upright, whether its controller accepts the
  landscape, refuses it or has no opinion;
- once the first view is gone from the window, one whose controller accepts the
  landscape is turned, on the next turn of the run loop, and one whose
  controller refuses it or has no opinion still is not;
- the view of a controller pushed on a navigation controller that was put in so
  is upright with it;
- in a bundle linked against 6.1 or 7.0 nothing in a window with no root is
  turned at all.

A game can keep its menus on controllers that accept the landscape and its
match on one that has no opinion, and draw the match a quarter round. In the
landscape window it has here, the match lay on its side.

So a controller of the guest's that accepts no landscape, in an app built
before iOS 6 whose interface another controller has turned, has its view made
the upright screen's size (`fitControllerView`), and the view gets a quarter
turn back as it goes into the window (`core/src/bridge/objc_bridge/left_upright.mm`).
What the guest says of its place afterwards, with `-setFrame:`, `-setCenter:`
or `-setTransform:`, is in the upright window's points and is made the landscape
window's, and `-frame`, `-center` and `-transform` answer in the upright one's.
Put into another view instead, the view is given that one's landscape
shape: on a device both were made upright, and were turned together. One with
GL in it is the renderer's to turn, as before. And one the app turned itself to
fill the upright window, as a game of iPhone OS 2 turns every page it loads from
a nib of 480x320, was level on the glass: its turn is taken off as it goes in
(`unturnWindowOverlay`), and it is level here.

Two controllers whose views both accept the landscape are both level here,
where the device left the second upright for as long as the first was there.

Which of them is the first is a matter of when its view went in, and not of
where it lies. On an iPhone 5 (`tools/devprobe/cases/fw_second_in_front.m`, in
a bundle linked against 4.3 that names no orientation) the first one's view was
the one turned with the second one's in front of it or below it, and when it was
brought to the front or put in once more with `-addSubview:`; taken out and put
in again it was the second. The window's root here is chosen in that order
(`GuestTransition.asTheyCame`, from what `noteAControllerViewInItsWindow` keeps),
and so is the controller whose word turns the app (`firstControllerIn`). One
case is not followed: the first view taken out and put in again was level on the
device, as the other one was, and with GL in it is taken here for a view of the
window's own, whose picture the app turns.
A game puts its GL view's controller in, one with its pages after it, and brings
the GL view to the front. Chosen by where the views lay, the root was the pages'
controller, which refuses the landscape, and the game was played on its side.

## An app turned for a later controller

A game can keep its menus on controllers that take portrait alone, and play on one
that takes the landscapes alone. Each view goes straight into the window in the place of
the one before it, and the game says nothing of a turn, or sets the status bar and no
more; it neither turns the view nor listens to the device. Two releases of one such game
were drawn wrong here: the play lay in the upright window 480 points wide, with a third
of it off the screen, or upright and on its side.

An iPhone 5 (`tools/devprobe/cases/fw_next_controller.m`, in a bundle linked against 4.3)
turns nothing there either. Once the first view a window was given has gone, its UIKit, that
of iOS 9, no longer turns the window's content at all: not with the device held on its side
as the next view goes in, not with the device turned after it, and not for a controller that
takes every orientation. The game shipped twice for iOS 3 and 4, so the UIKit it was made with
did turn the play; that is followed, and not the later one.

So in an app linked before iOS 6, and after its launch, the controller whose view is the
first among those in the window now is looked at, on the next turn of the run loop, whenever a
controller's view goes in or a view is taken out. Where it refuses the way the app is shown
and takes a landscape, the app is turned to that one, as if the person had turned the device
(`turnForTheControllerLeftInTheWindow`, `ios32::turnForALaterController`): the guest has the
landscape screen, its windows are laid out again, the controllers are told, and the host is
turned. When a controller that takes portrait alone follows, it is turned back. An app that was
in landscape from its launch is not: the view of such a controller is left upright in it, as
above.

Not for a root the app set itself, which UIKit turns; and not where the app turns its own
world: a GL view of the window's own beside the controller, or a view that refuses the turn.

The root the launcher gave such a window stays the first controller for as long as it is
alive, though its view has gone. Who is asked about a turn, and whose view is turned in the
window, go by the views that are there.

## A page decides which way up

A game can be played across by one person and upright by two at one table. Its
controller takes the landscapes at the launch and portrait alone once the second game
begins, and the app has itself turned: it puts up a page that takes portrait and takes
it away on the next line. UIKit before iOS 6 asked at each of the two, and nobody else
had to say anything. Here the controller's answers were those of the launch, nothing was
asked again, and the upright table lay in the landscape screen with its near and its far
end cut off.

On an iPhone 5 (`tools/devprobe/cases/fw_mind_changed.m`, in a bundle linked against 4.3
that names a landscape alone; the answers are `tests/data/device_mind_iphone5_ios9.txt`):

- as a page goes up, the page is asked about the way the device is held, the way the app
  is shown, and then portrait, the landscape that is 3, the landscape that is 4 and
  upside down, up to the first it takes. The controller under it is asked about that one,
  and where it takes it too, the whole app is turned there and told. A page of
  `UIViewController`'s own takes portrait alone;
- as the page goes, the controller that is left is asked in the same order, and the app is
  turned to the first it takes: back to the way the device is held, in an app that takes
  that again;
- where the two agree with the way the app is shown, nothing turns.

The launcher does the same (`turnForAPage` in `runtime_rotation.mm`, told by the hooks on
`UIViewController`'s presentation and dismissal), from the launch's end on and in an app
whose controller answers the question itself. The app is turned inside the call, the page
not yet up; the device stays as it was, so nobody hears of it, and the host's scene turns
once UIKit has begun with the page. What the app says of the bar as it is asked is not
heard.

Three things are otherwise. A page that takes what the controller under it refuses turned
the phone's status bar and itself, and left the one under it; that page stands upright in
the landscape screen here ([An upright page over a landscape
game](#an-upright-page-over-a-landscape-game)). Upside down is tried on an iPad alone, as
everywhere. And a page of a framework's -- a mail, a leaderboard -- decides nothing, nor
does a sheet of an iPad's, which leaves in sight what is under it.

`IOS32_TURN_FOR_A_PAGE=0` turns for none.

## One view given to two controllers

Before iOS 6 an app could give a view to one controller and then to another, a
library's for one, and today's UIKit raises for the second. The era let the later
one have it: the view knew that one alone, and the first kept it as it was. The
bridge lets go of the first as the second is given it (`shared_view_once` in
`bind_classes.mm`). One given a view it has already is given nothing, and the view
stays the later one's.

Of the two UIKit asked and told the later one. On an iPhone 5
(`tools/devprobe/cases/fw_shared_view.m`, in a bundle linked against 4.3) the first
is never asked about the orientation and hears nothing of the turn at the launch,
whichever of the two accepts it and though the app puts the view in as
`[first view]`. Told here as well (`tellControllerWhichWayUp`), the first
controller of a game gave the view, in its `-willRotate`, its size in pixels, and
the game's menu lay on its side at twice its size. So a controller whose view is
another's is told nothing (`itsViewIsAnothers`).

A view given to the second when it is in the window already was turned for the
first, and the second hears nothing of that turn (`aLaterControllerHasItsView`).
On the iPhone 5 the first was asked and told of every later turn of the device as
well, the view turned with it, and the second of none (`fw.asked.passed`); here it is
the second that is, and the view is turned the same.

## A controller whose view was in the window first

An app can put a view into its window and make it a controller's after that: in
the controller's own `-loadView`, with `-setView:`, or in its main nib, where the
outlet is set when the view lies in the nib's window already. An iPhone 5 learns of a
controller as a view of a controller's goes into a window, and at no other time
(`fw.asked.own`, `.early`, `.given` and `.nib`, `tools/devprobe/cases/fw_asked_last.m`,
in a bundle linked against 4.3). Such a controller heard nothing at all: no
`-viewWillAppear:`, no question about the orientation, at the launch or at any turn of
the device after it, and the window and the bar stayed upright. Put in once more, as its
controller's or from further down in the window, it was no different (`.own`, `.moved`);
taken out and put in again it was an ordinary one from there on (`.back`).

Here it was asked about every orientation as the app was launched, and turned with the
device. A game whose `-loadView` puts its GL view into the window draws its world for the
last orientation it was asked about, and was upside down.

So a view that is in a window as it becomes a controller's is marked
(`aControllerIsGivenAView`, from the replaced `-setView:`), until it is taken out or its
controller is made the window's root, and a controller with such a view is passed over
by all that looks for the controller of a window (`itsWindowNeverHeardOf`): it is asked
nothing and turned by nothing, and the launcher makes no root of it. This is for an app
linked before iOS 6. `IOS32_VIEW_IN_BEFORE=0` treats it as any other.

One small thing is not followed: asked what its `interfaceOrientation` is, such a
controller answers the landscape it accepts first, and on the iPhone 5 the one the
device was held in.

## A controller inside another's view

Before iOS 5 there was no containment. An app put one controller's view inside
another's with `-addSubview:`, and UIKit said nothing of it to the inner one:
no `-viewWillAppear:`, no `-viewDidDisappear:`. The app said it by hand or did
without. Since iOS 5 UIKit does say it, to apps linked against that: on an
iPhone 5 with iOS 9 a bundle of SDK 4.3 is told nothing and one of 5.0
everything (`fw_nested_appearance` of `tools/devprobe`).

Told to an old app, it does harm. A picture book took a page's pictures down in
the page controller's `-viewWillDisappear:`, which it sent itself as it turned
the page. The settings, presented over the page, had UIKit send it too, and
the book came back to a black page.

So the four are not passed on (`appearanceIsLeftUntold`) where the app is linked
before iOS 5 and the view is anywhere inside the view of another controller that
is no container of UIKit's to it. A view straight in the window, or in a plain
view there, is told, as on the device; and an inner controller that itself
presents another hears of that, and of its view's being taken out once that is
over, if no other has covered the outer one since. What the first half of a pair
settles goes for the second, whether or not the class has a method for the
first. Where the app sends `-viewWillAppear:` by hand before it puts the view
in, UIKit takes that for its own and does not send it again: it settles nothing,
and the second is asked where the view is by then (`hearTheFirstHalves`;
`fw_nested_late`). A game's screen asks for its opening title in a
`-viewDidAppear:` the game sends by hand. Sent it by UIKit as well, the game
began its first level twice, on two threads, over the same pilots. (One told all
four by hand and put straight into a window hears UIKit's as well on the device,
and not here.) The pages of a container that is nested are told too, which the
device does not do: an app of the time sent `-viewWillAppear:` to its navigation
controller by hand, and what comes of that cannot be told from UIKit's own.

What such a container says of its pages is another matter. A navigation
controller's delegate was told of each page that would show and that was shown,
as soon as the page was laid out, whether or not the controller itself heard
that it appeared: on the iPhone 5 (`fw_nested_shows`) a bundle of SDK 4.3 with
one in another controller's view hears "will show", "did show" and nothing else.
Today's UIKit says the second in the navigation controller's own
`-viewDidAppear:`, so one whose class has that method, and was left untold,
showed its pages without a word. UIKit's own method is sent in its place, past
the guest's (`aNavigationControllerSaysItShowed`). A score library's dashboard
is one, and its own delegate: it lays a frame round its page as it hears "did
show", and over a landscape game the frame kept the upright page's 320 points
over a page of 480. It is said once of a page. UIKit of iOS 16 says it at the
layout still, so what the delegate has heard is noted as it hears it (a page
there hears the first half of its appearing alone). The view taken out and put in
again says nothing more, on the phone or here.

The book's settings are a plain `UIViewController` with the view of its
navigation controller in it. A presentation is the guest's by the classes in
its tree, and there are none in that one, so nothing the launcher does for a
presented screen was done. One the guest presents is now taken for its own
where it is exactly one of UIKit's plain controllers
(`Ios32GuestPresentsAPlainOne`).

A child made with `-addChildViewController:` by an app linked before iOS 5 is
told nothing either, unless the parent is a container of UIKit's
(`controllerIsContained`): the method is there on iOS 9, and what it does of an
appearance goes by the SDK (`added` of `fw_parent_key`).

Nor was the inner one's view turned. Before iOS 6 UIKit turned the view a window
or a presentation had, and what lay in it went with it: on an iPhone 5
(`tools/devprobe/cases/fw_page_within.m`, in a bundle linked against 4.3) a
navigation controller's view inside a page has no turn of its own, whether the page
accepts the landscape or refuses it. The bridge tells each controller by itself, and
where a game draws its own landscape in an upright window it turned each one's view
as well: the inner one first, while the window's shape was still the page's, and a
score library's page lay on its side. So the outer controller is told first, and the
inner one is told and not turned (`controllerWhoseViewHolds`,
`tellControllerWhichWayUp`).

What is presented in such a window is turned each time it comes, a page and a
navigation or tab bar controller alike. Those two an app often only makes to present,
and never asks for their view, which is what a controller is told by otherwise: they
stood on their side in every game of the kind. A page presented a second time hears
nothing more, and its view alone is turned. One whose controller refuses the landscape,
or has no `-shouldAutorotateToInterfaceOrientation:`, stays upright, as it did there.

## A parent the app says

With no containment before iOS 5, an app that laid out its pages by hand could
still say whose they were: `[page setValue:home forKey:@"parentViewController"]`,
or a `-parentViewController` of the page's own class. Then the page's
`-navigationController` answered. The page's view went wherever the app put it,
into the window or another controller's view.

As a controller's view goes into a window, UIKit asks the controller for its
parent since iOS 5, and raises `UIViewControllerHierarchyInconsistency` where the
parent is none of the controllers whose views the view goes into. iOS 9 looks
only for an app linked against 5.0 or later (`fw_parent_key` of
`tools/devprobe`); today's UIKit goes by what the launcher was linked against. A
music game's settings said their parent so, and never opened.

So, for an app linked before 5.0, UIKit is answered nil by `-parentViewController`
where the parent said is not one of those controllers
(`objc_bridge/said_parents.mm`). The app itself is answered with what it said,
through the method and through the key. So are the questions UIKit answers by
going from parent to parent -- which navigation controller, tab bar controller or
split view the page is in, who presents it and what -- and a page that presents or
dismisses another does it through the parent, as it did.

UIKit does not hold the parent. One said by the key that is freed before its page is
taken out of the page then (`aSaidParentHasEnded`): iOS 16 goes from parent to parent
as a view has disappeared, and the launcher ended there.

A `-parentViewController` of the app's own class is told to UIKit only where UIKit
has made the page a child of that controller, whatever the SDK. Outside a window
today's UIKit looks for the controller at the top by asking the page for its
parent and beginning again at the page: with an answer UIKit does not know of
itself, it never ends, and loading the page's view ended the launcher. iOS 9 does
that too to an app linked against 9.0. One linked against 5.0 it raises for, and
here nothing is raised.

## What a presented page is in

UIKit of today has views of its own between the window and what is shown in it: a
`UIDropShadowView` in a `UITransitionView` over a window's root, and a
`UITransitionView` over a page presented full screen. On iOS 9 a root's view is in
the window itself. So was a presented page's, for an app linked before iOS 8: put
where the view of the controller that presents it had been, which UIKit takes away
meanwhile, and that need not be the window (`fw_presented_in` of `tools/devprobe`).

An app that laid its pages in a view of its own could count on it: the way back
from a game's page is a method of the game's view, sent to `[self.view superview]`.
From a page presented over another in that view it went to UIKit's view.

So the app's `-superview` answers what it did (`Ios32ToldSuperview`): the window for
its root's view, and for a page presented full screen, in an app linked before 8.0,
the view the presenter's was in, noted as it presents. Where that view is gone it is
the window. An iPad app's page or form sheet is left with UIKit's, though it is
shown full screen here: apps give the view around a sheet a size of their own.

UIKit's views are still where they are. A view the app adds to its own, under the
page, stays under it here, and lay over it on the device. What the app names to
`-bringSubviewToFront:` or `-sendSubviewToBack:` as a child of the view it was told
is moved with the view of UIKit's that holds it, as for
`-insertSubview:aboveSubview:` (`fw_window_stack`). The view named may be of a class
of the app's own: such a view lies in the guest's memory and its word is no handle.
A game that brought its picture to the front so and then took the first of the
window's views away had taken its picture away, and left its cover up.

A social library of 2009 puts the view its page was presented over back into the
window, as the ground of the page, and brings `[page.view superview]` to the front.
It takes every system but iPhone OS 3 for iPhone OS 2, where that was a view of
UIKit's. On iOS 9 it is the window, for an app linked before 8.0, and a window named
to itself moves nothing: the ground covers the page there (`fw_presenter_put_back`).
Here it brings the page forward (`Ios32HolderOfAPageIn`).

A page nobody gave a style counts as full screen: UIKit has answered the page sheet
for it since iOS 13. An iPad app's page then decides the status bar too, as it did.

As a page goes down with an animation, the presenter's view is in a `UITransitionView`
from the next line on, for an app linked before 8.0; in one of a later SDK it is in
nothing until the end (`fw_presenter_within`). An app that keeps a controller for its
song picker, with a view that lies in the menu's, dismisses the picker as its delegate
and takes `[[self view] superview]` out: UIKit's view, and its own with it. Today's
UIKit puts the presenter's view back where it was as the dismissal ends, and there it
lay over the menu and took every touch. It is taken out again then, unless the app put
it into a view itself meanwhile (`Ios32TakesTheTransitionOut`). The stand-in for the
picker, and Game Center's, are presented full screen on such a controller, as those
screens were (`Ios32PresentSeeThrough`): over the app, with the presenter's view left
where it lay, what the app took out was its menu. On any other they stay over the app,
since full screen there would be nothing behind their notice. And the delegate of either
is told first and takes the screen down itself; what it left up is taken down after it.

The view UIKit takes away is that of the outermost controller round the one that
presents. Where that view was under a quarter turn, UIKit of the day put it back so,
behind the page as that went down (`fw.back.*`,
`tools/devprobe/cases/fw_back_to_a_turned.m`); today's puts it back level at the size of
what holds it. What it had is kept as the page is presented and given back
(`Ios32PutBackPresentersTurn`): while the page is still on its way, and again as UIKit
ends, which gives the view that size once more. A game in a navigation controller, whose
page presented a sign-in page, had its menu lie on its side when that had gone: it was
the page's own view whose turn was kept.

## A screen presented or dismissed at once

`-presentViewController:animated:completion:` without an animation used to be
over when it returned: the controllers had been told, the views had changed
places and the completion had been called. So was a dismissal. With an animation
it had begun. Since iOS 8 UIKit puts both off to the end of the turn. On an
iPhone 5 with iOS 9 an app of SDK 4.3, 6.1 or 7.0 still has them at once and one
of 8.0 or 9.0 later (`fw_present_at_once` of `tools/devprobe`). Today everything
is later.

Apps relied on it. A plug-in of the time shows a film over a game: it puts the
view of a plain controller into the window, presents its player on that, and
when the film is over dismisses the player and takes the view out on the next
line. With the dismissal still to come, UIKit put the view back a moment later.
It was empty, it covered the game, and no touch reached the game again
(`fw_removed_presenter`).

So, for an app linked before iOS 8, the main run loop is turned in the call until
UIKit has made what it was asked for (`ObjCBridge::finishTransition`): a few
milliseconds. The mode is the launcher's own. Only UIKit's part is to run there,
as nothing else would have run on the device: a timer of the default mode does
not fire in it, and the guest's timers in the common modes, its display link,
what its threads gave to the main thread, the pump and the end of the turn for
the handles all wait until after it.

A second screen asked for from the first one's `-viewDidAppear:` is made in the
same turn, though after that method has returned and not in it. What is left to
the end of the turn as before: what is asked for during the launch, on a
controller in no window of the app's, and inside a block of the main queue,
where the loop does not serve that queue and UIKit needs it.

UIKit says what has ended in just such a block: a button of an alert or a sheet
pressed, the dialogue gone, a popover put away. AVFoundation says so of a film. An
app that takes a page down at that moment had the page stay: a social library's
white sheet stood over the game for good (`fw_removed_presenter`,
`fw.remover.told.*`). So the stand-ins tell the app from a source of the main run
loop, on the next turn (`Ios32SayFromTheMainLoop`). What is left to be made later is
what the app asks for in a block it gave the main queue itself, or as an animation of
UIKit's ends.

When two screens are dismissed together the one in the middle hears that it
appears and disappears, which iOS 9 did not say.

## An iPad app's popover on a phone

An iPad-only app is told it is on an iPad, and what it puts into a popover is
sized for that screen. The stand-in (`Ios32PopoverController` in
`standins_alerts_popovers.mm`) presents it as a popover on the phone too, and
UIKit gives it the room there is: 28 points are kept free at each side and the
arrow takes 14. On a phone held upright a page of settings 540 points across lost
its right third, with the switches on it.

- **It is seen whole.** The content's view is given a scale and UIKit a smaller
  size, so that its frame fits and its bounds, which is what the app lays out in,
  are what it asked for (`popoverContentScale`; `m32run --popover` says it for a
  size and a room). Where there is less room beside what the popover points at
  than on the screen, it has no arrow rather than a smaller page. A list that is
  longer than the screen keeps its size and scrolls, and so does a page that
  named no height; those are scaled for their width alone.
- **The size is the page's.** Before iOS 7 `contentSizeForViewInPopover` and
  `preferredContentSize` were one property, 320 by 1100 until it was set, and a
  navigation controller's was its top page's with 44 points for the bar
  (`tools/devprobe/cases/fw_content_size.m`, on an iPhone of iOS 9: built against
  4.3 and 6.1; against 7.0 and 9.0 they are two). Today they are two for every
  app, and UIKit's popover reads the newer, so a page that names its size by the
  older name was 320 by 480. The one the app's SDK has is asked first and the
  other after it. A page may name its size in its `-viewDidLoad`, its
  `-viewWillAppear:` or later, and the next page pushed has its own: the popover
  is fitted again. A `popoverContentSize` the app sets stands over all of them.
  Today's navigation bar is taller than 44 points, and the difference is added to
  such a size, so that the page has the height it had.
- **It is dark blue behind a clear page**, for an app linked before iOS 7. That
  was the popover's own picture, and apps wrote on it in white; one that draws a
  popover of its own after Apple's calls the picture's file a blue ground. Today's
  is light glass. The colour, or the one the app gave the popover, is put on the
  view the content is in: given to the presentation controller, it has UIKit run
  the content on under the arrow, with its top edge cut.
- **Its bars are settled**, as the launcher settles the bars in the app's windows,
  which the popover is not in (`GuestChrome.settleGuestBars`).

When it goes the content has its own size back and no scale: the app may show it
elsewhere. One that is up as the session ends goes with it, for the list of those
that are up is the process's: the next app's bars were settled over a page of an
app that had ended, and the launcher ended there. `IOS32_POPOVER_FIT=0` leaves the
cutting to UIKit.
`check_a_popover_on_a_phone_is_seen_whole` runs the stand-in on Mac Catalyst, and
`tools/devprobe/cases/fw_popover_fit.m` in an app that is told it is on an iPad.

## Which file of a picture an app is given

A picture's name is the name of several files: "Board.png" beside "Board@2x.png" and
"Board@3x.png", each also for one device ("~iphone"). UIKit takes the one made for the
screen it runs on, and the screen it runs on here is the host's. An app told a screen
of scale 2 was given an iPhone 6 Plus's files where it had them, and an iPad app of
before iOS 5.1, told a scale of 1, an iPhone 4's. Drawn by UIKit they are the same
size and only sharper. A game that makes a texture of one reads its pixels, and had
two or three times as many as it asked for.

The file is the told screen's (`pictureFileFor`). An iPhone 5 on iOS 9 chooses so
(`fw.picture.files`): "@2x~iphone", "@2x", "~iphone", the plain one; "@3x" only where
nothing else is there, or by +imageNamed: where there is a plain one and no "@2x", and
only for an app linked against iOS 8 or later. On a screen of 1 it is the plain one, and
"@2x" where that is all there is. It holds for +imageNamed:, +imageWithContentsOfFile:
and -initWithContentsOfFile:, which are given the bytes of the file chosen
(`pictureOutOf`), and by a told scale (`toldScreenTraits`) for a catalog's picture and
+imageNamed:inBundle:compatibleWithTraitCollection: without traits. A name in a nib and a
guest class below UIImage are UIKit's to look up.

An iPad app of iPhone OS 3.2 could also name a file "Board@2x.png" before the ending
meant anything. A game that had doubled the pictures of its phone version did, and
asked for them by the whole name; its boards and titles were drawn in a quarter of
their places. iOS 9 halves them too, for an app of any SDK (`fw.image.named.2x`), and
the game is as small there. What is followed is the system the app was made for: for an
app linked before 4.0 on a screen of 1, a picture whose name the app itself ends so has a
point to each pixel.

`check_a_picture_is_the_file_made_for_the_told_screen` asks for each of the files the
iPhone 5 was asked for.

## An old iPad app's split view

Until iOS 8 a split view held upright showed its second page alone, across the
whole of it. The delegate was handed a button for a bar of that page's, and a
popover with the first page in it (`-splitViewController:willHideViewController:
withBarButtonItem:forPopoverController:`); on its side both pages were in, 320
points of the first, a line, and the rest. Today's UIKit keeps the first page in
either way, over the left 320 points of the second, and sends none of those
messages. A recipe book drew its page under its own list and had no button to
bring the list back with.

An app linked before iOS 8 has a split view of this side's
(`Ios32SplitViewController`, `standins_split_view.mm`), made for the class's name,
for a nib that holds one and for a class of the app's own over it. It does what an
iPhone 5 of iOS 9 does for an app that says it is on an iPad
(`tools/devprobe/cases/fw_split_view.m`, built against 4.3, 5.1 and 7.0): when
each page is loaded, where each lies, what each and the delegate hear. For an app
linked before iOS 5.1 the button brings a popover, and after that the first page
slides in over the second, which a swipe does too. A delegate that answers no to
`-splitViewController:shouldHideViewController:inOrientation:` keeps both in.

- **Which way up is the app's orientation**, not the view's shape: a split view
  1024 points across in an upright app has its first page out.
- **It turns where both its pages do**, before iOS 6. The launcher asks it, as it
  asks a tab bar's chosen page.
- **A page's `-splitViewController` is answered for the app alone.** UIKit asks it
  of every controller, and would send this one messages of its own.
- **A class of the app's may place both pages itself** in a `-viewWillAppear:` it
  does not pass on. Both are in the view by then, and they stay as it put them
  until the app is turned.
- **Two messages are sent that iOS 9 leaves out** and its headers promise: that the
  first page comes back as the app is turned on its side, without which a dead
  button stays in the app's bar, and that the popover is about to show it.

An iPhone refuses one, as it does a popover. An app linked against iOS 8 or later
has UIKit's own. `IOS32_ERA_SPLIT_VIEW=0` gives every app that, and
`check_an_old_ipad_apps_split_view_has_its_first_page_out_upright` runs the
stand-in on Mac Catalyst.

## An app's film

`MPMoviePlayerController` is the launcher's own (`Ios32MoviePlayer`), over an
AVPlayer. It says what the device's says, in the device's order (`fw_movie` of
`tools/devprobe`). Once the file is open: where the film comes from, what it holds
(video and audio, 3, for a film without sound too), how long it is, that it is the
one now playing; that it begins, where it does by itself; that it can be played, how
large it is, that it is prepared and read in; and, once there is a picture, that it is
ready for display. An app may wait for any of these before it puts its film on the
screen or goes on without one.

A film the app stops is not open any more, and all of it is said again as it is next
played or prepared. The finish of a `-stop` gives the reason a film that reached its
end gives, 0. 2, "user exited", is Done's alone. With the reason 1, a film that cannot
be played, the error is beside it.

The player of an `MPMoviePlayerViewController` and the controller have one view between
them, whichever is asked for it first (`fw_movie_controller`): an app may put the
controller's into its window, and take the player's out when the film is over. The film
lies in a view inside that one, which turns it upright on the display; the app is
not told of the inner view. Only while the controller has the view is the film turned,
as UIKit turned the controller's on a device: an app that takes the view from the player
and never asks the controller for its own has the film lie as it placed the view.

Three things differ. `-playbackState` says playing as soon as `-play` is sent, where
the device begins once the file is open. At its end a film is stopped here and paused
there; and the finish is said before that change of state, not after it.

Before iPhone OS 3.2 there was no view to place: a film played over the whole screen, in
a window of the player's, always for a device held in landscape with the home button on
the right. Games played upright made their films for that, lying on their side in the
file, so that they stood upright on the screen. So on an upright host the film of such
an app is laid out a quarter turn round, and fills the screen; or for the orientation
the app gave the player with the private `-setOrientation:animated:`. A game that draws
its landscape across the upright screen has its film the way it draws. On a host turned
to a landscape a film lies as the game does (`filmTurnInItsWindow`).

From 3.2 a film plays in the view the app places, and `-setFullscreen:` puts it up over
everything, in a window of the player's that is listed and the key one while it is up.
Only while that view is in a window: asked before, the iPhone 5 did nothing, neither then
nor once the view was in one (`fw_film_asked_early`). The asking was kept here and done
later, and a game was black for it. It asks as it makes the player, plays the film in a
window of its own, notes the key window just then, and shows that again when the film is
over; what it had noted was the film's window. An app that notes one while a film is
rightly up shows nothing with it afterwards: the device's was empty by then, clear, and
went with the player (`fw_film_windows`), and here one that has come down stays down. Two
differences are left. The device moves an inner view of the film into its window and here
the whole view moves; and a film that has played out stays fullscreen there until the app
asks for none, where here its window comes down at the finish.

A game whose loop is a thread of its own starts its opening film from there. UIKit
refuses a window made off the main thread, so what such a thread asks of the player is
done on the main one from the start (`mainThreadOnlyStandInSend`), and of the other
stand-ins that are no views and put views up. Only the making of one and the reading of
a number stay where they are: a loop asks a film on every frame how far it is. A film
let go of goes with its window at once, from whichever thread. An iPhone 5 of iOS 9 does
not begin a film that is started so (`fw_movie_era_thread`); that is not followed, for the
games were sold and showed theirs.

## How wide a web page is laid out

`UIWebView` had a switch for it, `scalesPageToFit`, which `WKWebView` has not. On
an iPhone of iOS 9 (`tools/devprobe/cases/fw_web_width.m`):

- **Off**, as it is until an app sets it, every page is held at scale 1 and cannot
  be zoomed. It is as wide as its viewport tag says, and scrolls where that is
  wider than the view; a tag that names no width, or no tag, makes it as wide as
  the view.
- **On**, it is as wide as its tag says, 980 without one, and shrunk to the view.

Either way a page is told so from its first script on: with the switch off, one in
a view of 480 by 320 finds a window of that size while it is still being read
(`tools/devprobe/cases/fw_web_heights.m`).

On is `WKWebView`'s own way. For off a script (`Ios32WebViewFitSource` in
`standins_webview.mm`) writes the page's tag, or puts one there, as the page ends,
and keeps what it said for a switch turned later. Until then a page without a width
in its tag would be 980 wide, and a list of games that zooms itself to the height it
is told as it is ready stood past the view's edge, with its way out. So another
script (`Ios32WebViewFitAsReadSource`) puts a tag in before anything of the page is
there and takes it out again, which leaves its word standing, and writes one of the
page's own as it comes in. `check_a_page_is_held_from_its_first_script_on` runs both
on pages of the Mac's WebKit.

A page with a tag of its own was once left alone:
a recipe book's says that it is not to be zoomed and no more, and its list of
ingredients, in a column of 268 points, was laid out 980 wide. And on once wrote
every page the width of the view, over a tag that said another.

One difference is left: with the switch on, a page whose tag asks for the
device's width and whose contents are wider was shrunk until they fitted, and
scrolls here. `check_a_page_is_as_wide_as_uiwebview_made_it` runs the script on a
page's tags.

## What an app hears of the keyboard

UIKit posts notifications as the keyboard comes, changes and goes, with its frame. An
app makes room for it with those, and today's differ from the era's in how often they
come and in where they say the keyboard is.

**How often.** An iPhone 5 posts one set for each change: willChangeFrame and willShow,
or willHide, and the two of what it did once it is there. The next text field is a set of
its own, though the keyboard is the same; in a web page the next field is a set of its
going and one of its coming. The UIKit of iOS 16 and later posts up to four sets for one
step, with the same frame or with another at the last, and in a page says nothing of a
going. A library's sign-in dialogue made its web view larger at each willShow in
landscape and smaller at each willHide: nine of the one and one of the other later, it
covered the dialogue's own close button and nothing but white was seen.

So the app is told as the phone did (`ios32/keyboard_told.h`): a set where the keyboard
comes to another place or is another field's, and none that is the last one over again; in
a page, its going first; a going only where it had come. What UIKit says once the keyboard
is there belongs to the set that began it. iOS 27 ends a going that the next coming cuts
short where the keyboard still was; the app is told the end it was told at first.

The guest's observers of the six names are registered with a notification centre of the
session's own, and UIKit's posts are heard first and passed to it (`keyboard_notes.mm`).
UIKit's own listeners, the launcher's and those of a system page need every post and stay
with the default centre. An app's own post of one of the names reaches it unchanged. Not
sorted this way are an observer of every name there is and one of `CFNotificationCenter`,
who hear UIKit's own.

**Where.** UIKit gives the frames on the display. The guest's screen is fitted into it, so
an app on a 390-point display that moved its field by the 336 points it read moved it by
60 too many of its own. The frames are carried to the guest's screen, and what the keyboard
covers of it is told (`keyboard_frames.mm`), in whole points; off the screen it has the
same size, just past the edge.

Before iOS 8 the frame was on the upright window, whichever way the app was up. In
landscape an iPhone 5 tells a bundle of SDK 4.3 `0 0 162 568` or `158 0 162 568`, and one
of 8.0 `0 158 568 162`; the app had it in its page by `-convertRect:fromView:` with nil or
the window. It is told so here, though the guest's window is level here, and that send is
given the level frame in its place (`carryTheKeyboardsFrame`).

`UIKeyboardBoundsUserInfoKey` was all an app of iPhone OS 2 and 3 had for the height. It is
told as the keyboard's own size, the long side across. This is decided and not measured: iOS
9 gives the turned box in landscape, 162 by 568, and there is no older device to ask.

**For which window.** An iPhone 5 brings the keyboard up for a field in any window that is
shown, and the key window stays the key one. UIKit of today does so for the key window
alone, and a small window an app asked for a name in, shown and not made key, had none. A
guest's window whose field has just become the first responder is made UIKit's key window
(`installTheKeyboardInAnyWindow`). The guest's `-keyWindow` answers as before; its
`-isKeyWindow` and the two notifications about it say what UIKit did, unlike the phone's.

Measured with `tools/devprobe/cases/fw_keyboard_told.m` and `fw_keyboard_says.m`. On the
simulator of iOS 27.3 a page's script that focuses a field brings no keyboard up, with
`keyboardDisplayRequiresUserAction` off; on 16.4 and on the phone it does.

## A web page laid out in pages

From iOS 7 a `UIWebView` could lay a page out in pages (`paginationMode`,
`paginationBreakingMode`, `pageLength`, `gapBetweenPages`, `pageCount`), which is how a
reader turned a book's text into leaves. `WKWebView` has none of these, and the stand-in
had none either, nor `keyboardDisplayRequiresUserAction`, `allowsLinkPreview` and
others: the first that an app read or set ended it with an unrecognised selector.

Pages are CSS columns, as wide as the view and as high, each beside the last or below it,
and WebKit still lays those out as it did. A script puts the rules into each page
(`Ios32WebViewPagesRules` in `standins_webview.mm`), and into the one that is there when
an app changes its mind. In a view of 300 by 260, six boxes of 200 are five pages of 1500
by 260 to the right, 1580 with a gap of 20, and 300 by 1300 downwards, here as on an
iPhone 5 with iOS 9 (`tools/devprobe/cases/fw_web_values.m`,
`check_a_web_page_is_laid_out_in_pages`). A new page begins at a page break or at a column
break, whichever the breaking mode names. Lengths and gaps are kept as whole points.

What differs: with a `pageLength` a new page begins at a column break alone, whatever the
breaking mode says; pages that go to the left begin at the right, where the phone's view was
left at the last one; pages that go upwards are laid out downwards; and with
`scalesPageToFit` a page's viewport tag is still heard, where the phone laid a page out in
pages 980 points wide whatever its tag said, its words too small to read. The other
properties are kept and told, and passed on where `WKWebView` has one of the same meaning.
`keyboardDisplayRequiresUserAction` has none in public.

## The era's search screen

`UISearchDisplayController` still resolves, and raises as it is made, so an app is given
`Ios32SearchDisplay` (`standins_search_display.mm`) in its place, whether it makes one in
code or a nib does. What it does was read off an iPhone 5 with iOS 9
(`tools/devprobe/cases/fw_search_display.m`), the same for an app linked against 4.3 and
one against 7.0 unless said:

- the page's own `searchDisplayController` is the one made for it. The bar's `delegate`
  stays the app's, given before or after, and hears everything the bar says, first; the
  controller's delegate hears nothing of the bar;
- as the field is touched, `willBegin…`, and `didBegin…` when the animation is over. The
  navigation bar goes, the Cancel button and the scope buttons come, and the page under the
  bar is dark: black at 0.8, from iOS 7 on at 0.4;
- the results lie over the dark page while there is something in the field, whatever was
  found and whatever the app says to reloading. `willShow…` and `didShow…`, `willHide…` and
  `didHide…` come as that changes and at no other time;
- the Search key leaves the search on. Cancel, a touch of the dark page or
  `-setActive:NO` ends it, and empties the field, of which nobody is told;
- text put into the bar in code is looked for as typed text is, with a search on or not;
- a table with nothing in it says so, in UIKit's own words;
- `displaysSearchBarInNavigationBar` leaves the navigation bar, and does nothing for an app
  linked before iOS 7.

What differs: the page and the bar stay the views they are in, where iOS 9 moved the bar of
an app of iOS 7 or later into a view of its own and had the results fill the page behind it,
with an inset at the top; the title view of a bar in the navigation bar is the search bar
and not its field; the results are inset by what the keyboard covers, which iOS 9 added up
again at each change; and what iOS 9 got wrong for older apps, the results over the scope
buttons and the dark view in the wrong place over a scrolled table, is not repeated.
`check_a_search_goes_as_the_phones` runs a whole search on Mac Catalyst.

## The parts of a search bar

An app of the era gave its search bar a look by taking it apart: the background, the first
of the bar's `-subviews`, taken out; a picture put in at index 1; the text field looked for
by its class. An iPhone 5 with iOS 9 (`tools/devprobe/cases/fw_search_bar_parts.m`) told an
app linked before iOS 7 that the bar has the scope buttons, the background, the Cancel
button, the field and then what the app added, and a later one that it has a plain view with
those in it. A view put into the bar went to the same place among them, for both.

Today's UIKit has the field and the button in a further view, whose name begins with `_UI`.
Such views are kept from an app, and the field was kept with them. UIKit also raises at the
bar's next layout when the background is not there ("The application must not remove…"),
which was the end of an app that had taken it out, and each layout put the app's picture
over the field. So (`search_bar_parts.mm`):

- `-subviews` of the bar and of its plain view, and `-superview` of what is in them, answer
  as the phone's did, and an index an app gives is one in that list;
- a part of UIKit's that an app takes out stays where it is, clear, and is in neither
  answer until the app puts it into a view again;
- a view of the app's stays under what it was put under, through every layout.

What differs: the scope buttons are told without the view iOS 7 put round them; a part
taken out still has its `window`; and before the bar's first layout the field and the Cancel
button are told already. `check_a_search_bars_parts` runs the rules on Mac Catalyst.

## The parts of a control

The other controls were taken apart as the search bar was: a picture put into a navigation
bar at index 0 or 1, for a ground of the app's own; the dots of a page control given its
pictures; the lines across a picker looked for and hidden. An iPhone 5 with iOS 9 told an app
(`fw_control_parts.m`, `fw_bar_ground.m` and `fw_parts_changed.m` in `tools/devprobe/cases`)
that

- a bar has a ground, an image view, and then its items: the title and the buttons, or a
  button for each tab. What the app puts in is among them where it was put, and is drawn
  there. The next items go over all but the ground, and over what the app had put higher;
- a page control has a view for each page: before iOS 7 an image view of 6 points, 16 from
  the next, whose picture stays the app's until its page comes or goes; since then a plain
  view of 7 points;
- a segmented control has a view for each segment, from the last to the first once it has
  been laid out, each of which answers `-isSelected`;
- a picker linked before iOS 7 has a ground, for each wheel its paper, its rows and its
  shade, with a bar and a glass across them where it has a mark, and a frame over all; a
  later one has a view with the wheels in it and two lines;
- a progress view has two pictures, the whole way and as far as it has come.

Today's UIKit has other views, most of them in views whose names begin with `_UI` or are
Swift's, which are kept from an app. A toolbar and a page control said they had nothing in
them, and raised at an app that asked for the first of their views. A navigation bar told of
one, the view all its items are in: an app that hid it to be rid of the ground had no title and
no buttons. A picture put in at index 1 lay over them. So (`control_parts.mm`):

- `-subviews` of such a control, and `-superview` of what is in it, answer as the phone's did;
- a bar's ground is a view of this side's, made as the bar is first asked and lying right
  over what UIKit draws the bar on. Hidden, made clear or taken out by the app, it takes
  UIKit's with it, by a mask: UIKit gives its own view its alpha again at the bar's next page;
- where an app's view goes in a bar is remembered as how many of the items are under it, and
  the bar is put in that order at each layout (`Ios32SettleABar`). The rules are on UIKit's
  own methods and not on the app's sends, as apps exchanged `-insertSubview:atIndex:` and
  `-sendSubviewToBack:` of a bar for their own;
- a touch between the buttons, which today meets the view the items are in, is the app's
  view's (`Ios32TouchedUnderTheItems`);
- a page control of the app's has dots of this side's, and UIKit's are hidden;
- a picker has a view for each of the parts it has lost. They are clear, but for the ground
  and, since iOS 7, the two lines, in whose place today's has a grey field.

A bar no app has asked, or put a view into, is as UIKit made it.

One answer is not iOS 9's. An app linked before iOS 5 knew bars that drew their ground
themselves, below every view in them, and put its picture at the very back. iOS 9 has that
under the ground for such an app too, where nobody sees it; here it is seen.

Another is about the words of a segmented control. UIKit puts the segments in their places in
the control's `-layoutSubviews` and each word in the middle of its segment in the segment's own,
which comes after; `tools/devprobe/cases/fw_segment_words.m` read that on iOS 9 as it is today.
An app of 2010 hides the words and puts labels of its own where they are, in between the two,
and had them half a segment too far to the left. For an app linked before iOS 7 the words are in
the middle as the control's own layout returns (`installTheErasSegments`).

What differs besides: a view put between two items is told there and drawn under both, as
UIKit's items are in one view; the ground is told as a plain image view and the items by
today's names; the arrow of a bar's back button, the line over a toolbar and the space
between a toolbar's buttons have no view, and a touch there is not the next button's; the
tables of a picker are as large as today's; a single segment is not coloured by a `tintColor` of its own;
and the parts of a slider, a switch, a text field and a table's cell are today's.
`check_what_controls_are_made_of` runs the rules on Mac Catalyst.

## What a page says to its app

A page of the era spoke to its app by going to addresses of its own, and the app
heard of them in `-webView:shouldStartLoadWithRequest:navigationType:`. Of two that a
page goes to in the same moment WebKit goes to the last, then as now
(`tools/devprobe/cases/fw_web_goes.m`). What differs is when a page's timers go off. A
timer of no time was one of a millisecond, so one of 1 set before one of 0 went off
before it, and today's WebKit has it the other way round (`fw_web_timers.m`).

One SDK's page sets a timer of 1 that goes to one address and a timer of 0 that writes
the page and then goes to another. The two came together here and the app was asked about
the second alone. It counts what the page tells it, and checks each against the count, so
from there on it took nothing: the button that leads back to the game did nothing. A
script put into every page (`kIos32WebViewTimersSource`) makes the least time a
millisecond again.

A script put into a page shares its names with the page's own. The one above that writes
the viewport tag kept its three in variables, and a page with a function `m` lost it.

## What a page is told of its device

A page finds out where it is from the user agent, from `navigator` and `screen`, and
from the questions of its style sheets, and chooses its layout by them. Here all of
that was WebKit's of today, about the host: a page of an iPad app read "iPhone" and a
system 18_7, whose two figures one looking for a single one took nothing from, a screen
402 points wide, and the styles for a phone. On an iPad WebKit says it is a Mac, and
lays a page out as one's. What `UIWebView` told it was read off an iPhone 5 with iOS 9
(`tools/devprobe/cases/fw_web_agent.m`), and a page is told the same of the device the
guest is told (`Ios32WebViewEraSource` and `-ios32Agent` in `standins_webview.mm`,
`webUserAgentFor`):

- **The user agent**, `navigator.userAgent` and the header alike, names the system
  version the guest is told and an iPhone or an iPad; the engine's version and the
  build are that system's. A guest told the host's version gets what today's WebKit
  writes. What only asks this is answered without a page.
- **An agent of the app's own.** An app gave its pages one by registering it in its
  defaults under `UserAgent`. Registering is what does it, and not `-setObject:forKey:`:
  WebKit looks in a domain of its own, whose list ends in what is registered. A view
  settles on one when it first needs it. A header an app puts on its request is
  written over with the view's.
- **The screen** is the one the guest is told, upright whichever way the device is
  held, and so is `devicePixelRatio`. The questions of a style sheet and of
  `matchMedia` about `device-width`, `-height`, `-aspect-ratio` and `-pixel-ratio` are
  WebKit's to answer, so each is replaced by one that always or never holds: when the
  document has been read, and as a sheet that comes later has loaded. One about
  `resolution` never holds, for no `UIWebView` knew the word.
- **Names WebKit has dropped**: `WebKitTransitionEvent` and `WebKitAnimationEvent`,
  which a library looks for to tell whether a page can move things at all,
  `webkitAudioContext` with `noteOn` and its other old names, `document.width` and
  `height`, and `applicationCache`, which never has anything newer.
- **What a change to the document sends**: `DOMSubtreeModified`, `DOMNodeInserted`,
  `DOMNodeRemoved` and `DOMCharacterDataModified`, which today's WebKit no longer sends
  and a scroller of the era measures itself again on. They come from a
  `MutationObserver`, with the same names and targets in the same order, and only once a
  page listens for one.

What differs is that a change is told of when the script that made it is over, not
inside it, and that what a listener changes is not told of: one that marks itself busy
while it works would otherwise be called for ever. `availHeight` is the whole screen's,
as `-applicationFrame` is here. A page still has no `devicemotion`, no `showModalDialog`
and no `getMatchedCSSRules`. And WebKit opens a connection to a page's server ahead of
the request and may ask by another: a server inside the app that takes one connection
at a time waits on the first for as long as WebKit keeps it, and nothing WebKit offers
turns that off. `check_a_page_is_told_of_the_guests_device` runs it all on
this Mac's WebKit.

## A page's databases

`UIWebView` had Web SQL (`openDatabase`) and WebKit no longer does, so a script of
ours is the API in every page, and the host's SQLite answers it
(`core/src/bridge/objc_bridge/websql.mm`). What a page hears is as an iPhone 5 with
iOS 9 said it (`tools/devprobe/cases/fw_web_sql.m`):

- A transaction begins after the script that asked for it is over, and after the timers
  that script set for the same moment.
- A failed statement's error callback takes the transaction back by returning anything
  that counts as true, or by throwing. One that returns nothing, `null`, `0` or an empty
  string carries on as `false` does. Pages lean on it: the first read of a table fails,
  and its error callback makes the table and returns nothing.
- A number is bound as a real and `null` as null, and anything else as its text, `true`
  as well.
- `item()` past the last row throws `IndexSizeError`, and `insertId` where nothing was
  inserted `InvalidAccessError`.

One answer is not iOS 9's: a broken constraint is a `CONSTRAINT_ERR` (6) here. iOS 9
says `DATABASE_ERR` (1), because its SQLite gives the extended code (2067) and its
WebKit asks for the plain one.

## A view the app turned for its upright window

Until iOS 8 the window of an app in landscape stayed upright, whatever SDK the
app was built against, and UIKit turned the controller's view in it. What an app
put into the window beside that view it turned itself, by
`-statusBarOrientation`, and placed in the upright window's points. A social
SDK's sign-in dialogue of 2010 to 2012 goes over a game so: into the key window,
its middle at the middle of `-applicationFrame`, under
`CGAffineTransformMakeRotation(M_PI_2)` for LandscapeRight, growing from a
thousandth of its size. On an iPhone 5 it is level in the middle of the picture
(`tools/devprobe/cases/fw_turned_dialogue.m`, `fw.dialogue.*`). In a window that
is the long side across the turn was one too many, and the dialogue lay on its
side in the lower left corner, half of it off the screen.

So a view straight in such a window that the app gives the quarter turn of the
landscape it is told, at any scale, is placed as it was in the upright window
(`standUprightIfTurnedForIt`, by `aViewIsTurnedForTheUprightWindow`): it is asked
as the app sends `-setTransform:`, as a view already turned goes into the window,
and at a settle, for one turned while the window was still upright at the launch.
From then on it is one of the views of the section above: what the app says of
its place and what it hears of it are in the upright window's points. A view of
the window's own size, turned to fill it before it goes in, is the screen's
content and is levelled as before (`unturnWindowOverlay`); a window of its own
with nothing but such a panel in it is kept upright whole ("A window that stayed
upright"). One of the window's size that is in the window already as it is turned
is placed like the smaller ones: another SDK of the time puts its full page in
level, the long side across and its middle at the upright window's, and turns it
as an animation ends (`fw.dialogue.whole`). One of that size whose middle is said
to be the landscape window's own, read off its bounds, is in the middle of the
upright one (`middleInTheUprightWindow`). A view GL is drawn in is turned elsewhere, and
so is a controller's.

But for a controller's view that fills its window, straight in it or the root's, which
the app turns by hand where it lies. In its day UIKit, or the app at its launch, had
given the view that very turn in the upright window, and the same turn said again
changed nothing. Here the view is level, the launch's turn taken off when the window was
laid across, and was turned on its side: a game does it each time it puts its menus back
over the picture it plays in. So the quarter turn of the landscape the app is told leaves
such a view level (`keepAControllersViewLevel`), and the middle or the frame of the upright
window, said of it after that, is the whole of this one. Any other turn, place or size is
the app's as it gives it.

The controller of such a page is told of no turn. An iPhone 5 asks a score
library's navigation controller, whose view is in a plain one the library turned,
about the orientation once, as the view goes in, and sends it no `-willRotate…`
and no `-didRotate…`; the same where the plain view goes in first and where the
controller's own view is the one turned (`tools/devprobe/cases/fw_page_beside_the_game.m`,
`fw.beside.*`). Told here like any other controller that accepts the landscape, a
library turned its plain view once more on hearing it, and its page lay on its
side over the game. So a controller is told nothing
where its view, or a plain one round it, carries the app's quarter turn or had it
taken off by `unturnWindowOverlay`, and it is not the one the window turned
(`aSelfTurnedViewIsToldTheTurn`; `m32run --own-turn` answers the rule). A page
inside another controller's view goes by that one. The one the window turned is
its root or the first the app put in, also while UIKit of the day keeps the
root's view in views of its own (`firstControllerIn`).

A view the app does not turn is level here and was on its side on the device
(`fw.dialogue.level`): the window it is put in may as well have been read for its
size, and nothing says which.

`IOS32_TURNED_FOR_UPRIGHT=0` leaves every such view as the app turned it, and
`m32run --turned-for-upright` answers the rule.

## A controller's own orientation

What a controller answers for `-interfaceOrientation` in an app linked before
iOS 6 was not the status bar's. On an iPhone 5 (`fw.barasked.*`, the same with
the 3.1, 4.3 and 5.1 SDKs and whatever the Info.plist names) it is settled as
the controller's view goes into a window: what that window was turned to, or
else what the bar was. The app may set the bar to anything after that and the
answer stays, for the page inside a navigation controller and for a view taken
out again too; only a turn of the device moves it. A controller that is in no
window answers what the bar is. And none answers an orientation it refuses: it
is then the first it accepts of portrait, LandscapeRight, LandscapeLeft and
upside down, and portrait for one that accepts none, or for one of
UIViewController's own. A navigation controller goes by its page. One that
accepts upside down alone is told portrait here: the device turns its window half
round, this side shows it upright, and an instrument that draws its strings by
the answer had them upside down under its own words.

A baseball game sets the bar upright for its news page, turns the page back by
what its controller answers, and as it takes the page away sets the bar to what
its controller answers. Told the bar, it stayed upright with its landscape
picture on its side. So the bridge keeps what each controller went in under
(`noteWhatAControllerEnteredUnder`), and `orientationAControllerAnswers` gives
that, or what the controller was turned to, by
`interfaceOrientationAControllerIsTold`. It asks the guest's
`-shouldAutorotateToInterfaceOrientation:` as UIKit did, and not from inside that
method. An app given the landscape screen has what its controller was turned to
once it has set the bar itself, and until then where the bar says the same: in a
window that was shown before its controller's view went in, UIKit answered
portrait for good. Any other is UIKit's to answer.

The same game had been laid out in the upright screen, since it had set the bar
to a landscape itself as it started. As it set it upright, the settle took it for
an app that says nothing and leaves its orientation to its controller, and gave
it the landscape screen under its page. An app that has said a landscape itself is
not asked that again (`g_turned_by_its_own_word`).

What a tab bar or split view controller goes by was not measured, and is
answered without the question. `IOS32_CONTROLLER_KEEPS_ITS_TURN=0` answers by
the bar, and `m32run --controller-told` answers the rule.

## A label's setter redraws it and lays nothing out

A label of the era drew itself. On an iPhone 5 of iOS 9 a setter that changed
something sent the label `-setNeedsDisplay`, once, and nothing where the value
was the one it had; no setter of a label's sent `-setNeedsLayout`
(`tools/devprobe/cases/fw_calls_back.m`, `fw.callsback.UILabel.*`). Today's
sends `-setNeedsLayout` and never `-setNeedsDisplay`, and an app that
overrides either sees it. One that set the font to fit the text in its own
`-setNeedsLayout` was called back by each font it set until the call slices
ran out ("guest re-entry too deep"). So while a send of the guest's sets a
property of a label of its own class (`GuestSetsALabel`), UIKit's
`-setNeedsLayout` runs and the guest's is not called, and the guest's
`-setNeedsDisplay` is sent once the setter is back, where the property
changed. `IOS32_LABEL_SETS=0` leaves both to today's UIKit.

## A landscape picture is turned for the landscape it was drawn for

Three pictures lie a quarter round in an upright rectangle and are turned
onto the landscape screen by the launcher: the window of a guest that turns
its own world (`GuestTransition.resting`), an app's launch image behind the
launch card (`LaunchIndicatorWindow.splash`), and a picture a main nib hangs
straight on its window, which UIKit never turned (`turnWhatTheWindowKept`; only
as the window is laid the long side across, not as it is given its upright shape
back, nor as it is given back a landscape one: as the host turns, UIKit gives every
window of the scene the other shape for a moment, and a page that fills the window by its
mask is upright in it then. `holdTheTurnedViewsOf` notes the size it took).
Each was drawn for one landscape, and the turn back is that landscape's and
no other. LandscapeLeft (4) is the home button on the left, the phone a
quarter clockwise from upright: the picture's top runs along the
rectangle's left edge and the turn back is a quarter clockwise.
LandscapeRight (3) is the home button on the right: the top along the right
edge, turned back a quarter anticlockwise. UIDeviceOrientation names the two
the other way round under the same numbers -- the interface leans one way
because the device leans the other. The launcher says all of it once, in
`ios32/Landscape.swift` (the numbers, the mask bit, the device's number,
UIKit's turn of a root view and the turn back), and the core reads an
orientation's name in an Info.plist once, in
`ios32::interfaceOrientationNamed`.

**The launch image.** iOS put an iPhone app's launch image on the glass as
the file is, never turned, with the phone already held the way the app
starts: an iPhone app's launch images are portrait files, and the names that
give a picture per orientation (`-Portrait`, `-Landscape`, `-LandscapeLeft`
and the rest) are an iPad's (Apple's App Programming Guide for iOS and the
iOS Human Interface Guidelines of the time, as remembered; no copy is here
and no device was looked at). So a landscape app's file is portrait with its
artwork drawn a quarter round for the landscape its plist starts it in -- its
`UIInterfaceOrientation`, or the entry of its supported array a device
launched it in -- and the 568-point files of such apps that were looked at
have the artwork's top along the file's left edge, LandscapeLeft's, as their
plists say. The launcher turned every such file LandscapeRight's way, so an
app that starts in LandscapeLeft had its launch image upside down behind the
card and the right way up once it arrived: the guest is either told
LandscapeLeft, its window turned for it, or is an app UIKit turned, upright
in whichever landscape the scene is in. It is turned now for the plist's own
landscape, read from the file before the boot
(`+[Ios32Runtime launchOrientationFor:]`, `Landscape.ofTheAppsArtwork`).
Not for the scene's: a plist that names both landscapes leaves the scene to
the system, which settled in LandscapeRight for a plist that starts the app
in LandscapeLeft. A landscape-shaped file --
an iPad app's `Default-Landscape` -- is drawn the right way up and is not
turned. The log says which: "launch image Default-568h@2x.png {320, 568},
turned clockwise as drawn for orientation 4, drawn into ...".

**A picture a window kept.** The same fact, for the same reason: such a
picture is the app's own artwork, often its launch image again, and is
turned for the guest's own word that turned the host where there is one,
then for the plist's landscape, then for the landscape the guest is told
(`GuestTransition.artworkTurn`).

That is as the app is launched. The device turned a controller's view and left the rest
of the window where it was on the glass (`fw.asked.gl` and `.any`,
`tools/devprobe/cases/fw_asked_last.m`, on an iPhone 5), so once the app has been turned
with the device the turn of what its window kept is that of the landscape it is in now,
and in the upright window it has none (`GuestTransition.keepFurnitureToTheGlass`). It kept
the first one: a game with its GL view straight in the window, which turns its own world
by what its controller is told, was upside down in the other landscape and lay on its side
once it was upright again. The log says "the ... its window kept is turned half round" or
"upright again".

That turn is this side's, and the app knows nothing of it. What it gives the view, or the
view's layer, after that is meant for the upright window, where the view stood level: its
`-setTransform:` has the turn made after it, its `-setFrame:` and `-setCenter:` are taken to
the landscape window, and the view and the layer answer what the app gave them
(`aViewHasATurnOfOurs` and `transformUnderATurnOfOurs` in `left_upright.mm`). A game that
sets its GL layer's transform to the identity each time the view is laid out had taken the
turn off with it: the view was then the upright shape in the landscape window, was given
that window's shape, and its picture lay on its side with a third of the window bare. The
turn the renderer gives a GL view with its old shape (`giveAViewItsShapeBack`) is such a one
too, but for the frame in a view of the app's own, which is answered as before.

It is a turn for that window, and stays there. A view the app takes out of it, or puts into
another view, is given back as the app left it (`aViewLeavesItsWindow`), and is turned anew if
it comes again. A score library takes its page out as soon as it is there, gives it a frame of
480 by 320 and a quarter turn of its own, and puts it back: with both turns on it the page lay
80 points to the right and 80 up. One that comes back turned by the app itself is level and is
given none (`keepFurnitureToTheGlass`). And a page may be turned while it stays: an upright
window's view that is given the frame of the landscape screen has that frame taken for the
window's bounds, and as the app's quarter turn follows, its bounds are made the wide ones the
app meant (`placeAViewLeftUpright`).

**A guest's window.** Turned for the landscape the guest is told it is in --
its own `-setStatusBarOrientation:`, then its plist's -- where that is a
landscape, and otherwise for the one the host is turned for
(`+orientationsFor:`: its word that turned the host, then its plist's),
which is what made it a landscape app at all (`Landscape.ofTheGuestsWorld`)
-- where the guest has not turned a view of its own that fills the window,
which decides it otherwise (below). A guest that sets the bar upright or upside down and is not turned by it --
a root of iOS 6 or later that does not allow the orientation (see
`aRootRefusesTheBarOrientation`), a phone, which has no upside down -- goes
on drawing for the landscape it had, and the bridge goes on answering it
with what it set. The turn read "LandscapeLeft or not": anything but 4 was
LandscapeRight's turn, and a LandscapeLeft app that said 1 or 2 came round
upside down at its window's next placement, with every press a half turn
from what was drawn under it. A guest that names the other landscape is
still followed, whether or not the host turns: an engine that turns its own
view says so with the bar.

A guest linked against iOS 6 or later says nothing by it on a device: on an
iPhone 5 the bar keeps the orientation it had whatever the root supports
(`fw.barset.*`), and a root whose `-supportedInterfaceOrientations` leaves the
landscape out is neither turned nor told, whatever it answers to
`-shouldAutorotateToInterfaceOrientation:` (`fw.turned.number.gl`). A game
answers 3 there, the number of its landscape and as a mask portrait alone, and
draws its world a quarter round in the upright view. So its view is left as it
stands (`tellControllerWhichWayUp`), and once started in a landscape its
setting the bar upright does nothing (`aSetOfTheBarDoesNothing`). A landscape
it says is still heard where its root allows it, as its word for how it
draws.

**A guest's own turn of its picture.** A guest that turns its own world
may turn its root view itself, as UIKit of the day turned a controller's: a
quarter clockwise ([0,1,-1,0]) for LandscapeRight, anticlockwise
([0,-1,1,0]) for LandscapeLeft. A phone of the day never turned that
window; the person held the phone the way the view was turned. Here the
screen stands for the phone held, so the window is turned back for the
landscape of the guest's own turn of the view that fills it -- the inverse
of that turn, and the two come out level -- and only where there is no such
view for the landscape the guest is told (`GuestTransition.quarterTurn(for:)`,
`Landscape.ofTheGuestsWindow`). Which view: down from the window through
what covers it, level -- UIKit's wrappers of a root controller's view, and
whatever the guest put there -- the first that covers the window turned, a
quarter and nothing else (`guestsOwnTurn(of:)`). A Unity 3 game told
LandscapeLeft by its plist turns its GL view for LandscapeLeft as it starts
-- it asks its root controller `-interfaceOrientation` where its plist names
no `UIInterfaceOrientation`, and turns by a table of its own that is
UIKit's turns -- and, by its own setting and in its own frame loop, for
LandscapeRight after its splash, telling neither the status bar nor anyone
else; the splash, a subview of that view given the other landscape's turn,
lies as the file does whatever the view's turn. Turned back for the
orientation it was told, its window and its view came to a half turn from
the splash on. The bridge has a window the launcher turns placed again on
the next turn of the main queue whenever the guest gives a view in it a
quarter turn (`Ios32AGuestTurnsAView`, through the hook that places a window
kept upright), and the placement finds the turn there. So it has whenever the guest
takes a view out that lay straight in the window or carries a turn: a score library's
page, turned for the other landscape than the game under it, had the window stay turned
for itself after it had gone, and the game's menu stood on its head.
`IOS32_OWN_ROOT_TURN=0` (docs/debugging.md) turns every window by the
orientation the guest is told, as before. A window kept upright is turned
for the panel in it, which is the orientation the guest is told.

**A controller's answer.** For the same kind of guest, a controller whose
class has no `-interfaceOrientation` of its own answers the orientation the
guest is told everywhere else (`hostInterfaceOrientation`, as
`-statusBarOrientation` and `-[UIDevice orientation]`), and not UIKit's, which
is read from a window and a scene the guest never sees and in one run of the
launcher's turns after a launch said portrait to a guest told LandscapeLeft
(`interfaceOrientationAControllerIsTold`, in the bridge's send). In an app
linked before iOS 6 it is the controller's own ("A controller's own
orientation"). It is not what turned such a Unity 3 game upside down: there
UIKit said 4 as well. A turn of the host on its way is still the answer while
there is one, and a guest handed the landscape screen is still UIKit's to
answer. `IOS32_CONTROLLER_TOLD=0` leaves it to UIKit. The view dump says each
view's turn, and the log each quarter turn a guest gives a view in its
windows.

`check_a_picture_is_turned_for_the_landscape_it_was_drawn_for` compiles
`ios32/Landscape.swift` on the Mac with a table -- each landscape's numbers,
where the turn back takes the edge UIKit's turn put a picture's top along,
and the two choices -- reads where the launcher asks them, and that no
quarter turn is written in the launcher outside that file, where a view
turned for each landscape ends up in a window turned back for each, and that
a window turned back for its guest's own turn is upright whatever the guest
is told; `check_a_window_is_turned_back_for_the_guests_own_turn` runs the
placement, cut from ios32/GuestChrome.swift, in Mac Catalyst's UIKit on
such a game's window as it starts and after its splash, and presses a
button where it is drawn;
`check_a_plist_orientation_is_its_interface_number` asks
`m32run --orientation-number`, and
`check_a_controller_is_told_the_orientation_the_guest_is_told`
`m32run --controller-told`.

## The status bar over a guest the display's shape

The launcher's Info.plist hides the status bar for the launch screen alone;
after that UIKit asks the topmost window's root controller, which over a
running guest is the overlay's (`GuestOverlayHost`), for
`prefersStatusBarHidden`, and it may be asked again at any time with
`-setNeedsStatusBarAppearanceUpdate`. A guest's own `-prefersStatusBarHidden`
never reaches UIKit, and its `-setStatusBarHidden:` reaches a UIKit that
ignores it in this mode. So the bridge keeps the guest's word itself and
tells the launcher when it changes (`ObjCBridge::guestShowsItsBarToTheHost`),
and the word is the one the guest's device read. For an app built before
iOS 7, or one whose plist sets `UIViewControllerBasedStatusBarAppearance` to
NO, it is the last `-setStatusBarHidden:` (`guestShowsTheStatusBarNow`, which
`-statusBarFrame` and the archived-view rule read). For any other, iOS 7
asked the controllers and ignored `-setStatusBarHidden:`, and so does this:
from the root of the guest's key window, through the controller presented
over it and the child a container names with
`-childViewControllerForStatusBarHidden` (UIKit's own for a navigation
controller, which today names the one on top -- today's answer, measured on
Mac Catalyst, not necessarily iOS 7's), to the `-prefersStatusBarHidden` of
the one at the end, read as the byte a guest's BOOL is -- and no, asking
nothing, where that method is still the framework's
(`controllerDecidingTheBar`, `barHiddenByController`). A presented controller
takes the bar only as iOS 7 let one: presented full screen in the style the
guest asked for -- which the bridge keeps before it makes every presentation
full screen -- or capturing the bar's appearance, or a form or page sheet on
a phone, where it covered the screen; never a form sheet on an iPad, a
popover or an alert (`presentedTakesTheBar`). The window is the guest's key
window, or a larger rooted window of its own above it. It is asked when a
settle has given the windows their roots and when the guest sends
`-setNeedsStatusBarAppearanceUpdate`, in that send while the guest's turn is
held (from a guest's thread, one question at a time on the main thread);
until it has answered, the plist's `UIStatusBarHidden` stands. And only
where the host's bar follows the guest's at all -- the guest the display's
shape, fitted to the display, the bar not kept (`HostStatusBar.follows`,
which the launcher tells the runtime): any other guest is asked nothing,
as before.

A device of the era drew its bar over the top twenty points of the app's
screen. An app that hid it drew there itself; one that showed it had its
root view laid out below it, at the application frame. So a guest whose
screen, the way round it lies on the display, is the shape of the whole
scene to within a hundredth -- an iPad app on a 9.7-, 10.2- or 12.9-inch
iPad, a 4-inch phone app on a 16:9 phone -- and that is fitted to the display
rather than to the 3:2 frame is placed as on its device: into the safe area
with the status bar's band given back, which on a home-button iPad is the
whole 768x1024 at a scale of one. The host's bar is then the guest's own:
hidden while the guest hides its bar, and laid over the band the guest's own
covered while it shows it, so the picture never moves when the guest changes
its mind and only the bar fades in or out. That holds while the host's bar
fits in the guest's band drawn at the picture's scale (twenty points times
the scale); where it does not, a guest that shows its bar is placed below
the host's as every guest was. Every guest that is not the display's shape
-- an iPhone app on an iPad, anything on a phone with a sensor housing --
has margins round its picture anyway and is placed, under a shown bar,
exactly as before.

Where the host's bar is laid over a guest's band it looks as the guest's own
did (`HostStatusBar.look`): for an app built before iOS 7, whose bar was
its own band above its content, a band is drawn in the overlay under it,
taking no touch, as tall as the guest's own bar as the picture draws it --
twenty of its points at the picture's scale below the picture's top, and
never shorter than the host's bar -- black with light text on an iPad or for
BlackOpaque, black and half see-through for BlackTranslucent (its plist's
`UIStatusBarStyle` or its last `-setStatusBarStyle:`), grey with dark text
otherwise; for one built against
iOS 7 or later there is no band, the guest's own picture being under the
bar as it was, and the text is light for a light-content or black style and
dark otherwise (`preferredStatusBarStyle` on the overlay's controller).

A window placed exactly over its scene -- such a guest on a home-button
iPad, at a scale of one -- keeps UIKit's scene-sized mark, since the
write-back measures it where it is. A half turn and a return from the
background then write the frame it already has; a quarter turn still has
UIKit resize it to the turned scene before the settle puts it back, as every
window was before the write-back.

The decision reads the guest's screen, its turn and word and the scene's
whole size, never the safe area, so hiding the bar cannot change it; the
room reads the safe area and the bar's height as it is when shown, and is the
same rectangle with the bar up or gone. Both are the pure functions of
`ios32/HostStatusBar.swift`, which `check_the_display_shape_gate` compiles
with a table. Before a boot the launcher reads the app's screen, the way it
is held and its plist's word itself, so the bar is already right while the
push plays; when the session ends the launcher's own controllers are asked
again at once, so the next boot measures the room a phone app is told under
a bar that is there. `IOS32_HOST_STATUS_BAR=shown` (docs/debugging.md) keeps
the bar over every guest and the old room.

## Who hears of the launch

The delegate, by one of its two methods. Where it has neither, an iPhone of iOS 9 tells
the application itself, if that is of a class of the app's own that has one of them, and
of nothing else is the application told in the delegate's place
(`tools/devprobe/cases/fw_application.m`). An app of iPhone OS 2 could be written so: a
subclass of `UIApplication` that hears of its launch, and in the main nib a bare
`NSObject` for a delegate. Told of nothing it stood at the picture of its nib for ever.
See `sendLaunchCallback` in `dispatch_runloop_cf_security.mm`.

The delegate hears of everything in an application's life before an observer of its
notification does, and so it is at the launch, as the app becomes active, resigns, goes to
the background and comes back, and when memory is short. `observeAppLifecycle` tells it from
an observer of the bridge's, which is therefore registered as the classes are bound: the
notification centre calls its observers in the order they came, and an application object's
`-init` or a `+load` may bring the app's first.

An application that is given no delegate at all is made its own here and is told what a
delegate is.

## The storyboard an app names

An app whose Info.plist has `UIMainStoryboardFile` builds no interface in its delegate.
What an iPhone of iOS 9 does (`tools/devprobe/cases/fw_main_storyboard.m`):

- the first scene's controller is made, and the delegate is asked for its `window`;
- where that is nil and there is a `-setWindow:`, a plain window is made and handed over,
  still without a root;
- the controller becomes the window's root, and the window stays hidden;
- the delegate hears of the launch;
- the delegate is asked for its `window` again, and that one is shown as the key window
  if it is hidden, which is when its root's view is made;
- `UIApplicationDidFinishLaunchingNotification` is posted.

So a window of the app's own class that `window` answers from the start is the one used,
one the launch puts in the first one's place is the one shown, and the first is never seen
then. A delegate that keeps no window gets none, and its storyboard is not shown. An app
that names no storyboard has nothing shown for it. See `main_storyboard.mm`.

The window made here used to be shown after the launch whatever the delegate had by then.
An app that gives its delegate a window of its own class had the first one over it for
good: its opening picture stood still, with its page at work underneath.

The view of the first one's controller is never made then. The launcher asks the root of
each window for its view as it settles them (`GuestTransition.adoptGuestRoots`), and leaves
alone one that has none in a window the guest keeps hidden.

## A device turned after the launch

A phone of the guest's day turned an app after its launch whenever the
phone was turned and the app had said it would turn. UIKit heard the
device first; it asked the top controller, and where that said yes it
turned the status bar, told the controllers and the application delegate,
and turned the root controller's view -- the window stayed as it was, and
before iOS 8 `UIScreen` answered the upright screen throughout. An app
that turned its own world heard the device's own notification, or the
question UIKit put to its controller, and turned as it decided. The
launcher held every guest to the orientation it started in.

Two things are done otherwise than the phone did, both for what the
launcher cannot see: an app that turns its own world is told no turn at
all, its picture kept upright by the scene's half turn and its
accelerometer turned to match; and an app that starts upright is turned to
the way the device is held at once after its launch, by a turn like the
others, as UIKit turned it, and not started sideways.

It now lets the host follow the device among the orientations the guest's
rule allows, from the launch's last settle on (`HostFollow` in
`ios32/Ios32App.swift`). The rule is the core's,
`ios32::orientationsTheGuestTurnsTo`, and its inputs are read the way the
guest's UIKit read them (`turnRuleNow` in `runtime_rotation.mm`):

| the guest | what it is turned to |
| --- | --- |
| its window turned by the launcher (it turns its own world) | the landscape it is told, and nothing else (below) |
| built before iOS 6, or naming no SDK | what the top controller's `-shouldAutorotateToInterfaceOrientation:` accepts: the guest's own answer; the top or selected child's for UIKit's navigation and tab bar controllers; portrait alone for `UIViewController`'s own. The plist did not keep a running app from turning |
| built against iOS 6 or later | what the plist allows -- or the delegate's `-application:supportedInterfaceOrientationsForWindow:` where it has one; all four where the plist names nothing -- taken with the top controller's `-supportedInterfaceOrientations` (all but upside down on a phone, all four on an iPad, where the guest has no answer of its own), and nothing where its `-shouldAutorotate` says no. A root the launcher adopted for a window the guest gave none is no root here, as UIKit turned nothing in such a window |
| no controller to ask | nothing |

The orientation the guest is told now is always among them, upside down
is only for an iPad -- a phone without a home button never presents it --
and the top controller is the root of the guest's window, or the
controller behind a view straight in it, and what that presents, to the
top. The questions are put with the guest's turn held a quarter of a
second, all of them at once. From iOS 6 they are put again when that
controller or the orientation changes, and every three seconds, a
controller being free to change its mind. Before iOS 6 a controller is
asked each of the four once, the one the guest is told last: UIKit of the
day asked only as the device turned, and a controller may act on the
question -- cocos2d's director turns itself in it and sets the status bar
to what it was asked, which is not heard while the rule asks
(`g_asking_the_turn`). It is asked again at a turn, with the orientation
the device turned to, as its UIKit asked it, and that answer is the one that
counts and is kept. So that there is a turn at all where it refused the
orientation before, it is asked about it as the device is held that way
(`+theDeviceIsHeldIn:`), and the scene is let go there on a yes. As a page goes
up or away it is asked as well ([A page decides which way
up](#a-page-decides-which-way-up)).

A change of what the scene is allowed waits for a presentation or a dismissal
in the guest's windows to end, as a turn the guest asks for does
(`HostTurnWait`): UIKit turns a scene that is in none of it at once, and
leaves a window behind that a transition is running in.

The host allows its scene that, both landscapes for any guest told a
landscape, and not upside down on a phone (`HostFollow.mask`); UIKit then
turns the scene when the device is turned to one of them, and never to
anything else on a phone. An iPad turns its scene whatever an app allows,
since the launcher is an app it may resize. Each turn of the scene reaches
the runtime from the overlay's controller as UIKit finishes it, and from
the follower's tick otherwise (`+theDeviceTurnedTo:from:`), and what the
guest was told before the scene turned is kept as its answer before
anything is decided, so a guest answered from the scene -- a landscape app
UIKit turned -- is not told the scene's new orientation by the back door.
The rule is asked again at the turn, as UIKit asked it, and where it allows
the new orientation the guest is told the turn in its era's order
(`ios32::stepsOfATurn`, run by `runTheTurn`):

1. `-[UIDevice orientation]` answers the device's new orientation;
2. the top controller is asked -- `-shouldAutorotateToInterfaceOrientation:`
   before iOS 6, `-shouldAutorotate` since -- and a no ends the turn;
3. `-willRotateToInterfaceOrientation:duration:`, or since iOS 8 the new size (below);
4. the delegate's `-application:willChangeStatusBarOrientation:duration:` and
   `UIApplicationWillChangeStatusBarOrientationNotification`, and where the bar is up
   `-application:willChangeStatusBarFrame:` and its notification with the frame it will
   have;
5. `-statusBarOrientation` answers the new orientation;
6. the delegate's `-application:didChangeStatusBarOrientation:`, its notification, and the
   frame the bar had in the same way;
7. between portrait and landscape, the guest's screen takes the new shape
   and its windows are placed and laid out again (below) -- before step 6 for an app
   linked against iOS 8 or later;
8. `-willAnimateRotationToInterfaceOrientation:duration:`, or before iOS 8,
   for a controller with only those, the two halves of iOS 3; since iOS 8 what was asked to
   run beside the turn as well;
9. `UIDeviceOrientationDidChangeNotification`, which the app's own
   observers heard after UIKit's;
10. `-didRotateFromInterfaceOrientation:` with the orientation each
    controller was turned from, and what was asked to run after the turn.

The frames are those `-statusBarFrame` answers in either orientation: before iOS 8 the
strip down the side of an upright screen, `{300, 0, 20, 568}` on an iPhone 5, whichever
way round the launcher has the guest's screen. A landscape app that read the bar's height
as `size.width` there, as one had to, was answered 320 for 20.

That is an iPhone 5's order, with apps linked against 4.3, 7.0, 8.0 and 9.0
(`tools/devprobe/cases/fw_turn_order.m`). The bar's end used to be told last, after
`-didRotateFromInterfaceOrientation:`, and each notification before the delegate. Of a bar
that is hidden a device tells empty frames, and here nothing is told.

The controllers are the root, what it shows of its children -- a
navigation controller's top, a tab bar controller's selected one, any
other's that are on the screen -- and what it presents, those of each
window on the screen for an app linked against iOS 6 or later, and only a
method of the guest's own is sent. One whose view is in no window, since a
page covers the whole screen, hears nothing, then or when it is back.

To an app linked against iOS 8 or later the turn is a new size. UIKit
sends the root `-viewWillTransitionToSize:withTransitionCoordinator:`, and
its own of that method does the rest: it sends the three older messages to
a controller that does not have the newer one, where its view is in a
window, and then asks its children, all of them, and what it presents. So a controller
that has the method hears that alone, and where it does not call `super`
nobody below it hears of the turn at all. Between portrait and landscape a
phone sends `-willTransitionToTraitCollection:withTransitionCoordinator:`
down the same way first, its height compact while it lies across, and to
what is presented whoever calls `super`. The launcher sends both with a
coordinator of its own (`Ios32TurnCoordinator`, one for each window; UIKit's
part is reached through an arm of the bridge in `msgsend_body_7.mm`): the size
is the whole screen the guest is told, whatever the controller's is; it is
animated, 0.3 of a second or 0.6 for half round, with the turn as its
`-targetTransform` and the window as its container; and it runs the blocks it is
handed, and the older messages of those that heard the first, in the order
they were asked for or told. An iPhone 5's answers for controllers that
stand in fourteen ways are in `tests/data/device_turn_sizes_iphone5_ios9.txt`
(`tools/devprobe/cases/fw_turn_sizes.m`). Before, every controller was sent
the three, and UIKit's own size of the window on the host's glass came
before all of it, 713.55x402 for 568x320.

Four differences are left. The root of a page that covers the screen has its
new size here as the turn is made, and there as it is seen again. Before
iOS 5 a controller's own children heard nothing, and a covered page of a
navigation controller heard the three as it came back; here both are told
with the others. iOS 9 sent the traits to an app linked before iOS 8
too, which was not built with them. And a page put over another without
covering it, a style of iOS 8's, is told together with the one below for an
app linked before that too.

Today's UIKit tells them as well: it turns the guest's windows with the
scene, sends `-willRotate` and `-willAnimate` before the launcher has heard
of the turn and `-didRotate` when its animation is over, and each controller
was told twice, the first time with the bar still in the old orientation and
whether or not the guest's rule allowed the turn. From the launch's last
settle on those calls are kept from the guest (`TurnTeller`,
`m32run --turn-teller`): while the launcher tells, a call reaches a
controller once, by itself or through a container that hands it on, and
outside of that only a send of the guest's own does. UIKit's size and traits
for a change of the window's size, whose coordinator has the window for its
container, never reach the guest: those of a presentation do. Two differences are left.
The windows have been turned when the launcher tells, so a controller finds
its view at the new size in `-willRotate` already, where a device had it
change at step 7. And an observer of the guest's hears the system's own
`UIDeviceOrientationDidChangeNotification` before step 1, while
`-[UIDevice orientation]` answers the old orientation, and then step 9's.

The steps run on the main thread with the guest's
turn held, and a guest too busy to give it is asked again a quarter of a
second later, eight times at most. Where the rule refuses the turn the
guest is told nothing, and a guest whose window the launcher turns is told
nothing of any turn. The log says each turn and its reason.

The shape of the screen follows a turn between portrait and landscape the
way a landscape app UIKit turned has it: the screen the guest is told turns
over and follows its orientation from then on (`giveTheGuestTheScreenOf`),
`-[UIScreen bounds]` still answers the upright screen for a binary from
before iOS 8 and the turned one since, and the settle gives the guest's
windows the new screen, which lays its root view out at the new size; the
launch's own question of which way up the guest runs is settled by the
turn. Nothing of the guest's is turned for it: the window is the scene's
shape. A turn between the landscapes, or between portrait and upside down,
changes no shape at all.

A landscape guest is followed between the two landscapes whatever it is
told, because its picture is upright in either: the scene is the way the
device is held, and what the window shows is the guest's own business. A
landscape app UIKit turned has a landscape window and nothing turned in
it. An app that turns its own world has its window turned back by the
quarter of the landscape it is told (`GuestTransition.quarterTurn`, asked
at every placement, which `Landscape.ofTheGuestsWorld` in
`ios32/Landscape.swift` says, the one place the two landscapes are told
apart), and goes on drawing for that landscape while the device is held in
the other: its window keeps its turn, and the scene's half turn alone
keeps the picture upright. A press goes back through the same turns and
lands on what is drawn under it, and the way out is placed in the scene's
own coordinates, so it is at the top right of the glass in either.

Such an app is told nothing of the turn, whether or not it listens to the
device. Told -- `-[UIDevice orientation]`, the notification, the question
before iOS 6 -- it turned its world as it decided, and nothing on this side
can see which it did. An app that reads `-[UIDevice orientation]` every
frame, turns its world for the other landscape the frame after it changes,
and says nothing with the bar had its window keep the turn for the first,
and its picture came up upside down. Waiting for a word and turning the window
itself when none came would be a guess either way -- silence is an app that
turned without a word as much as one that did not turn -- and a wrong guess
is the picture upside down. Told nothing, every such app draws for the
landscape it has, which the window is turned for. What it says of itself
with `-setStatusBarOrientation:` is still what it is told from then on, and
its window turns with it, as before.

What it steers by is turned to match. A guest told one landscape while the
device is held in the other -- or upright and upside down -- is handed the
accelerometer's reading half round, x and y the other way and z as it is,
so that a tilt it reads as to the right is to the right as the picture is
drawn (`ios32::accelerationIsTurnedHalfRound`, and
`newTurnedAcceleration` on the way into the guest's
`-accelerometer:didAccelerate:`). A UIAcceleration of this side's, made
for each reading and released when the call is over. Readings a guest
takes from Core Motion are handed over as they are. A simulator has no
accelerometer and its level reading is the same either way round; the log
says when the turn starts and stops: "the accelerometer the guest is
handed is turned half round: it draws for orientation 3 and the device is
held in 4".

After a half turn of the scene the follower says, of each of the guest's
windows, whether UIKit turned it with its scene: "a guest window (...,
root none) turned with its scene, now in orientation 4", or "is half a
turn behind" where its axis on the scene points against the one its
transform gives it (`GuestTransition.sayWhetherTheWindowsTurnedWithTheScene`).
On a simulator a window with no root controller turned with its scene and
stayed where it was put; nothing acts on the line.

A window that has a root controller is carried through the turn by UIKit
as it finishes it: turned half round, it keeps its place on the glass and
is turned about its own middle, so its frame comes out mirrored across the
scene. The window the launcher fits does not fill the scene -- its room
leaves the way out's strip and the home indicator's -- and an app of iOS 6
placed at 77.975,0 in a 874x402 scene was at 117.975,20 after a turn from
LandscapeLeft to LandscapeRight, its picture forty points right and twenty
down with its foot cut off. The turn had been heard and the windows settled
before UIKit moved it, and a turn between the landscapes changes no size,
so nothing placed it again. The follower notes when it hears a turn, and
for three seconds after it (`HostFollow.settling`) asks whether a window a
placement gave the guest's screen is no longer where a placement would put
it (`GuestTransition.aPlacedWindowWasMoved`, by the comparison a placement
leaves a window alone by, `isWhereItWouldBePut`) -- at the end of UIKit's
transition (`HostFollow.transitionEnded`) and at each tick of the follower --
and settles the windows where one is, which places it by the fit every
placement uses. Any turn the follower hears is watched so, whatever the
guest was told of it: between the landscapes, through portrait, or none at
all.

That was not enough. Turned LandscapeLeft, upright and LandscapeRight
within half a second, such an app came out at the same place, and nothing
had found the window moved: its centre, its turn and its size read where
they had been put, and no placement after the first quarter turn said it
had moved anything. Where the picture is drawn and where the window's
centre says it is are two questions, and only the first is the person's.
So where a window is -- for a placement deciding whether to put it there
again, and for the follower -- is where it is drawn on its scene by UIKit's
account, its bounds carried into the scene's coordinate space
(`GuestTransition.isInPlace`, `drawnAt`); and each placement moves a window
by however far UIKit draws it from where it was put, measures again, and
puts it back at its centre where the picture did not follow
(`keepDrawnWhereItIsPut`). A window drawn at its frame, which is every
window but one UIKit carried, is moved by nothing. The follower looks at the
windows as a turn is heard, as UIKit's transition ends, and 0.4 and 1.2
seconds after the last turn -- a turn that comes while the one before is
still animating cancels that one's looks (`HostFollow.lookAfterATurn`) --
gives UIKit's own views between a window and its root controller's view
their holder's bounds where a turn left one elsewhere
(`fillTheRootsHolders`; level views of UIKit's only, never the guest's), and
settles the windows where one is not where it would be put. A view the guest
turns inside its window -- a toolbar's buttons turned a quarter -- covers no
window and is none of these.

The log says "a guest window {568, 320} (root ...) is centred at ... and
drawn at ... where it would be put at ..., <when>; placing it again", "a
guest window centred at ... was drawn at ... on its scene; moved by ... so
that it is drawn where it was put" (or "... moving it did not move it
there; left at its centre"), "UIDropShadowView in a guest window (root ...)
was at ... in a holder of ...; given its holder's bounds", and, four times a
turn, "<when>: a guest window {568, 320}, hidden 0, root ...: centre ...,
frame ..., drawn at ..., layer at ...; would be put at ... with a turn of
...; inside it <the root's view> < <UIKit's holders>" for each of the
guest's windows and any other window of the scene that carries a fit of
ours ("a guest window in no list of the guest's").

Those lines found what had kept every placement away. A window UIKit
carries has the frame UIKit sets on it divided by the transform of ours
for its bounds, and one carried upright came back 319.99999999999994 by
567.99999999999989: under 320, so not "a screen's size", and as near the
upright screen it was told as makes no difference, so not "slipped" either
-- no settle placed it, and it stayed centred where UIKit carried it with
the landscape's turn ("..., not one a settle places"). The screen's size is
compared to a hundredth of a point now, as every other size a placement
compares, and a window a placement gave the guest's screen and carrying a
transform of ours is placed by a settle whatever its size
(`GuestTransition.aSettlePlaces`); a window whose centre or turn is not
where a placement would put it is then put there.

And held upright, a landscape app whose plist names both landscapes is
started in the one its plist starts it in (`HostOrientation.mask(for:)`,
from `+launchOrientationFor:`): the one iOS turned the status bar to
before its first line and its launch image was drawn for. Asked for
either, the system settled in LandscapeRight whatever the plist said. The
device takes over at the launch's last settle.

An app whose plist starts it upright and names a landscape too is turned
to the way the device is held as it is tapped, at once after its launch,
where its plist names that one (`ios32::turnAtTheLaunchFor`, told the
launcher's scene orientation by `+setHeldOrientation:`;
`+turnWithTheDeviceAtTheLaunch`, from the launch's last settle). A phone of
its day launched it upright and UIKit turned it at once; its views were
made at the upright size, and the turn -- the rule asked, the controllers
told in their era's order, the screen's new shape between the bar and
`-willAnimate` -- grew them to the landscape one, each by its autoresizing
or its own layout in the callbacks. Started on the landscape screen
instead, an app of iOS 6 made its root view at the landscape size, its
background and stack at sizes worked out from its own idea of the
orientation, which was upright, and was then told it was turned to a
landscape it was already in: it showed its content 320 points wide in a
568-point window, the rest black, until a controller it presented later
filled the width. The template's array of all four counts on an iPad,
which required it, and not on a phone, where it says nothing; a phone held
upside down is not turned, an iPad is. An app that turns its own view
(Unity 3) is left upright, as before.

`IOS32_ROTATE_AFTER_LAUNCH=0` (docs/debugging.md) turns nothing after the
launch, starts every app in its plist's first orientation and holds the host
to it, as before. `check_the_rule_a_running_guest_turns_by` asks the rule
through `m32run --turn-rule`; `check_a_turn_is_told_in_its_eras_order` asks
the order through `m32run --turn-steps` and runs `runTheTurn`, cut from the
runtime, on Mac Catalyst's UIKit with controllers, a delegate and observers
that say what they are sent; `check_a_landscape_guest_turns_between_the_landscapes`
runs `HostOrientation.mask(for:)`, `HostFollow.mask`, `Landscape` and
`quarterTurn` there, with the picture and a press through both turns and the
landscape an app is started in held upright, and asks what the guest is told
turn by turn
(`m32run --told-after-turns`), which way the accelerometer is handed over
(`m32run --accel-half-turn`, and `newTurnedAcceleration` run there with a
reading of the device's), and whether a window is half a turn behind its
scene; `check_a_window_uikit_carries_through_a_turn_is_placed_again` runs
`isWhereItWouldBePut`, the follower's three seconds, the shift that keeps a
window drawn where it is put, a holder's fill and which windows a settle
places there, with views placed as windows are, mirrored or carried as
UIKit carries one, and placed again;
`check_no_turn_to_an_orientation_the_rule_refuses`
and `check_an_app_of_both_is_turned_the_way_the_device_is_held`
(`m32run --launch-turn`, `--turn-screen`) the rest, the order check
running an app launched upright through the turn at its launch, back to
portrait and to each landscape, its views laid out whole at each.

## A device the app turns itself

`-[UIDevice orientation]` is read-only, and an app that wanted to be turned
without the phone being turned -- a player with a button for the whole
screen, a page that is landscape only -- set it by its key:

    [[UIDevice currentDevice] setValue:@(UIInterfaceOrientationLandscapeRight) forKey:@"orientation"];

or by the method that key is for, `-[UIDevice setOrientation:]`, which Apple never
published: sent as it is, by `-performSelector:withObject:`, or by an
`NSInvocation` once the device had said it has it. UIKit took that for the
device's own report. An iPhone 5
(`tests/data/device_told_iphone5_ios9.txt`, `tools/devprobe/cases/fw_device_told.m`)
turns the app inside the call where its rule allows the orientation, tells
it as any other turn, and answers the value from then on, one that is no
way to hold it upright included. A value it does not turn to is told by
`UIDeviceOrientationDidChangeNotification` alone, and the same value again by
nothing, or by the notification to an app linked before iOS 6.
`+[UIViewController attemptRotationToDeviceOrientation]` turns an app that
would not be turned before to where the device is, if it would now, without the
notification.

Today's UIKit turns nothing for the first, and for the second the host. Both are the
launcher's while a guest runs (`installTheDevicesOrientation` in
`call_guest.mm`, `onGuestSetsItsDevice` in `runtime_rotation.mm`): the turn is
the one above, with the scene still the other way. What an app sets during its
launch is done at the launch's end, instead of the turn to the way the
device is held.

The host's scene is then turned as well, and kept there: it is allowed that one
orientation (`HostFollow.guestSetItsDevice`) until the device is held another
way than it was, when its own report takes over again, as it did there. Turned to
the orientation the app had set, the device changes nothing, and from there it is
followed as before.

Two differences are left. `-didRotateFromInterfaceOrientation:` and what was asked to run
after the turn come before the call returns, where a device's come with the
end of the animation. And from iOS 6 on that phone turned its status bar to an
orientation the app had refused, without the app; here the bar stays.

The method's own sends are the bridge's to answer (`setsTheDevice`), each by setting the
key: the phone does the same for both, in all that is above. Today's UIKit has the method
still and turns nothing for it, which left such an app upright with its landscape page.

`tests/checks/turns.py` runs both parts on Mac Catalyst's UIKit and compares what
is heard with the phone's answers: the coordinator and `runTheTurn` with the
controllers of the case itself, and the setting of the device with the app's
rule allowing and refusing it.
