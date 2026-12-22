// The order the windows over a running guest are stacked in.
//
// Three of them belong to this project and none of them can see the other two:
// the bar is Swift, the spinner is Swift, the dialogue window is the bridge's
// and is compiled from C++. Each used to carry a number of its own, and the
// third time that went wrong was a share sheet with the launcher's bar drawn
// across the top of it -- an alert-level window under a bar at alert+1, which
// is exactly what the two numbers said and what neither file said. They are
// written out here together instead, so that the order is a thing to be read
// rather than three numbers to be found and compared.
//
// Front to back, and why each is where it is:
//
//   chrome     the launcher's way out of a guest, and the reason this order is
//              the way round it is. It is above anything the guest can raise
//              -- UIWindowLevelAlert is what an app of this era asks for when
//              it wants to be over everything, and a guest is entitled to ask
//              -- and it is above the dialogue window as well, which it was
//              not until the apps below were tried.
//
//              The dialogue used to be frontmost, on the reading that a
//              dialogue is not chrome around the guest but the question being
//              asked, and that nothing of ours may cover it. That is right
//              about a question and wrong about these apps. Their servers have
//              been gone for a decade, so the alert on screen is usually a
//              notice that the service has ended, and its one button opens the
//              App Store or a web page rather than dismissing anything. One
//              raises a notice that the server cannot be reached the moment it
//              launches; measured with the old order, a tap on the way out
//              went to the dialogue window's own dimming view and the app
//              could not be left at all. A question that cannot be answered
//              and cannot be escaped is not a question, and the way out has to
//              outrank it.
//
//              It costs the corner of a share sheet, which is the case that
//              made the dialogue frontmost in the first place: the way out is
//              now drawn over the sheet's dimmed edge. That is a forty-point
//              disc where it used to be a bar across the whole width, and a
//              sheet can be dismissed by anyone who would rather use it.
//
//              And where a screen the dialogue window holds reaches the way
//              out's place -- the camera a guest opens, full screen, whose
//              switch is in that corner -- the way out is pressed as it is
//              over the guest's picture: half lit, a tap at it going through
//              to the screen, and a hold of two seconds asking. The window
//              says when what it holds changes (below), and the launcher asks
//              then. See WayOutOverHostScreens in ios32/GuestChrome.swift.
//
//   dialogue   the bridge's own window, for everything modal a guest raises --
//              alerts, action sheets, the share sheet. Over the guest and over
//              the spinner, and under nothing but the way out. Untouchable
//              while it holds nothing, so the levels below keep every touch
//              they would otherwise have had; see Ios32HostWindow.
//
//              The whole scene, except where the way out is an item of a bar
//              of the launcher's, in the launcher's window at the back --
//              beside iOS 27.1's vertical bar, or where the launcher's
//              navigation bar is in the band across the top beside the status
//              bar: there it is the rest of the scene beside the bar's column
//              or below the band, and so is the spinner, so that a notice a
//              guest raises -- whose dimming takes every touch in the window
//              -- leaves the way out to be pressed. See Ios32DialogueRoomKey
//              below and WayOutInTheBar in ios32/GuestChrome.swift.
//
//   launching  the spinner shown while a guest boots. Under both because it is
//              part of the launcher's chrome rather than over it -- what it
//              covers is the guest's half of the screen, which is empty until
//              the boot finishes. It is never up at the same time as a
//              dialogue: it goes away in the same breath the guest arrives in.
//
// Below all three are the guest's own windows, wherever the guest put them,
// and below those the launcher's root.
//
//   root       the launcher's own window, the one the list is drawn in. While
//              a guest runs it paints the black behind the guest, edge to
//              edge and opaque, and it is a window of UIWindowLevelNormal like
//              any other: whatever the guest put below that level was under
//              the black and never seen. A library of the iPhone OS 3 years
//              shows its dashboard in a window at UIWindowLevelNormal - 1 and
//              slides the app's own window away to uncover it, which is a
//              thing a guest is entitled to do -- on a device nothing was
//              below an app's windows but the glass. So for the length of a
//              session the root is moved to Ios32LauncherRootWindowLevel(),
//              and back to UIWindowLevelNormal when the session ends. The
//              guest's levels are not touched, so their order among
//              themselves is the one the guest gave them.
#pragma once

#include <TargetConditionals.h>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>

// Functions rather than constants because UIWindowLevelAlert is an extern
// const: a `static const` initialised from it is not a compile-time constant in
// C, which is the language the Swift bridging header is parsed as. A static
// inline is imported by Swift, compiles in C, ObjC and ObjC++, and keeps the
// three levels defined in exactly one place.
static inline UIWindowLevel Ios32LaunchingWindowLevel(void) {
    return UIWindowLevelAlert;
}
static inline UIWindowLevel Ios32DialogueWindowLevel(void) {
    return UIWindowLevelAlert + 1;
}
static inline UIWindowLevel Ios32ChromeWindowLevel(void) {
    return UIWindowLevelAlert + 2;
}

// Where the launcher's root is while a guest runs: below every level a guest
// has a reason to name. The levels UIKit itself defines are 0, 1000 and 2000
// and a guest's are those give or take a few, so this is five times further
// down than any of them is up.
//
// A finite number and not the least a CGFloat can hold. A level is a thing
// UIKit sorts by and may do arithmetic on, and the launcher has to be able to
// do one more subtraction itself: a guest that names a level at or below this
// one has the root moved to one below that -- see
// GuestTransition.keepLauncherRootUnderGuest -- and one below infinity, or
// below a number too large to have a neighbour, is the same number.
static inline UIWindowLevel Ios32LauncherRootWindowLevel(void) {
    return UIWindowLevelNormal - 10000;
}

// The key, on the layer of the launcher's window at Ios32ChromeWindowLevel(),
// of an NSValue holding the CGRect, in the scene's coordinates, the dialogue
// window is given: the rest of the scene beside the column of iOS 27.1's
// vertical bar, or below the band across the top the launcher's navigation
// bar shares with the status bar, while the way out is an item of that bar.
// Absent otherwise, and the dialogue window is then the whole scene. The
// launcher puts it there and fits the dialogue window it finds; the bridge
// reads it as it fits the window for a presentation (Ios32HostPresenter), so
// that one made later is given the same. A function, for the reason the
// levels are.
static inline NSString* Ios32DialogueRoomKey(void) {
    return @"ios32DialogueRoom";
}

// Posted by the dialogue window when what it holds has changed shape, or may
// have: a presentation's container came into it or went out of it, or it was
// laid out again by a turn or a new size. A turn of the main queue after the
// change, once for whatever changed in that turn, with the window as the
// object. The launcher's way out, which is in front of that window, asks then
// whether a screen in it is over the control (GuestControls.
// reconsiderTheHostsScreens, ios32/GuestChrome.swift). A function, for the
// reason the levels are.
static inline NSNotificationName Ios32DialogueWindowChangedNotification(void) {
    return @"Ios32DialogueWindowChanged";
}

#endif  // TARGET_OS_IPHONE
