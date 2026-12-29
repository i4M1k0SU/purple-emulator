"""Ways a guest's screen stayed blank or took no touch: the film's window, the 3.x player's private calls, a bundle asked for by no class, a hidden controller adopted, a controller's view stretched over its siblings."""

from __future__ import annotations

import re
import subprocess

from tests.harness import M32RUN, PRIMARY_IMAGE, check, read_source
from tests.harness import tier  # noqa: E402


@tier("anywhere")
def check_a_film_played_before_any_window_has_its_own() -> None:
    """The 3.1 player's window exists where the guest has made none.

    An opening film is played from the first lines of the launch callback and
    its skip overlay added to `[[app windows] objectAtIndex:0]` on the next.
    On the device that was the film's own window. Here the window was only
    made over one of the app's, the list was empty and the launch raised
    "index 0 beyond bounds for empty array".
    """
    print("\na film played before any window has a window of its own")
    src = read_source("core/src/bridge/objc_bridge.mm")
    up = src[src.index("- (void)ios32PutUpOwnWindow {"):]
    up = up[:up.index("\n}\n")]
    check("the window is made whether or not the app has one to be over",
          ("if (!over) return;" in up,
           "[[UIWindow alloc] initWithFrame:over ? over.bounds : Ios32GuestScreenRect()]" in up,
           "bridge->putUpSystemWindow((void*)_ownWindow);" in up), (False, True, True))
    check("...a level above where the app's own will go, or above the one it has",
          "_ownWindow.windowLevel = (over ? over.windowLevel : UIWindowLevelNormal) + 1;" in up,
          True)
    rect = src[src.index("static CGRect Ios32GuestScreenRect() {"):]
    rect = rect[:rect.index("\n}\n")]
    check("...and the size of the screen the guest is told it has",
          ("ios32::screenOverride()" in rect,
           'sscanf(spec, "%ux%u", &w, &h) == 2 && w && h' in rect,
           "return UIScreen.mainScreen.bounds;" in rect), (True, True, True))
    # What makes it the first of -windows and the key one is the bridge's, and
    # was there already: a system window is listed with the guest's own.
    bridge = src[src.index("void ObjCBridge::putUpSystemWindow(void* window) {"):]
    bridge = bridge[:bridge.index("void ObjCBridge::takeDownSystemWindow")]
    check("...listed among the guest's windows and key while it is up",
          ("adoptWindow(window);" in bridge, "key_window_ = window;" in bridge),
          (True, True))
    still = up[:up.index("UIWindow* over = nil;")]
    check("a guest that placed the film's view, or was built for 3.2, still gets none",
          ("if (_ownWindow || (_view && _view.window)) return;" in still,
           "if (sdk >= 302) return;" in still), (True, True))


@tier("anywhere")
def check_the_3x_players_private_calls_are_answered() -> None:
    """-setOrientation:animated: and -movieView, the 3.x player's private pair.

    A game can send the first from its frame, every frame, and each send
    raised an unknown selector; a subclass can perform the second to lay its
    controls over the picture, and its film's start was abandoned there.
    """
    print("\nthe 3.x film player's private calls are answered")
    src = read_source("core/src/bridge/objc_bridge.mm")
    mp = src[src.index("@implementation Ios32MoviePlayer\n"):]
    mp = mp[:mp.index("\n@end\n")]
    turn = mp[mp.index("- (void)setOrientation:(NSInteger)orientation animated:(BOOL)animated {"):]
    turn = turn[:turn.index("\n}\n")]
    check("the orientation is recorded for the film's layout, and turns nothing itself",
          ("_orientation = orientation;" in turn, "transform" in turn), (True, False))
    check("...and the view the film is drawn in is the one -view answers",
          "- (UIView*)movieView { return [self view]; }" in mp, True)
    # A third game rewinds its intro with -setCurrentTime: as it fades out.
    check("...and its own name for the playhead is the public one's",
          ("- (NSTimeInterval)currentTime { return [self currentPlaybackTime]; }" in mp,
           "- (void)setCurrentTime:(NSTimeInterval)time { [self setCurrentPlaybackTime:time]; }"
           in mp),
          (True, True))


@tier("local")
def check_a_bundle_asked_for_by_no_class_is_the_guests() -> None:
    """+[NSBundle bundleForClass:nil] answers the guest's bundle.

    Foundation answers the main bundle, which is the launcher's. An engine
    that builds its read-only path from that bundle's executable path had
    every file it opened looked for beside the launcher.
    """
    print("\na bundle asked for by no class is the guest's own")
    out = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                         capture_output=True, text=True).stdout
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    got = dict(re.findall(r'^  (\S.*?\(\d\))\s+(\d+)$', out, re.M))
    for line in ("bundleForClass:nil is the guest's bundle (1)",
                 "...and so is a class of the host binary's (1)",
                 "...and a system class's is its framework's (1)"):
        check(line, got.get(line), "1")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "bundleForClass:") == 0 && guest_bundle_) {'):]
    arm = arm[:arm.index('strcmp(sel_name, "mainBundle") == 0')]
    check("a class of the guest's is still answered first, with its framework's where it has one",
          arm.index("frameworkBundleHolding(sg->second)")
          < arm.index("if (!asked || of == NSBundle.mainBundle || of == hostBundle()) {"), True)


@tier("anywhere")
def check_a_hidden_controllers_view_is_not_adopted() -> None:
    """A window's root is not taken from a view the guest keeps hidden.

    An app hangs a tab bar controller's view on its window, hidden until its
    button is pressed. Adopted as the root and told it appeared, its child's
    -viewWillAppear: hid the game's drawing view, and the screen stayed white.
    """
    print("\na hidden controller's view is not adopted as a window's root")
    src = read_source("ios32/GuestChrome.swift")
    fn = src[src.index("static func adoptGuestRoots() {"):]
    fn = fn[:fn.index("guard let vc = w.rootViewController else { continue }")]
    check("hidden views are passed over before any is asked for its controller",
          ("guard !sub.isHidden else { continue }" in fn,
           fn.index("guard !sub.isHidden else { continue }")
           < fn.index("guard let vc = sub.next as? UIViewController else { continue }")),
          (True, True))
    check("...so no root is set and no appearance sent for one",
          fn.index("guard !sub.isHidden else { continue }")
          < fn.index("w.rootViewController = vc")
          < fn.index("vc.beginAppearanceTransition(true, animated: false)"), True)


@tier("anywhere")
def check_a_view_adoption_would_stretch_over_a_sibling_is_not_adopted() -> None:
    """A window's root is not taken from a view that would grow over another.

    UIKit gives a root's view its window's size. A library's bare controller,
    its view framed at nothing and added over a game's GL view, became the
    window's size and took every touch; a navigation controller's view made
    short enough to show the app's own bar grew over the bar. The window of the
    day had no root and resized nothing. UIKit's sizing is the device's, so
    this reads the source.
    """
    print("\na view that adoption would stretch over a sibling is not adopted")
    src = read_source("ios32/GuestChrome.swift")
    fn = src[src.index("static func adoptGuestRoots() {"):]
    fn = fn[:fn.index("guard let vc = w.rootViewController else { continue }")]
    guard = "guard !wouldBeStretchedOverASibling(sub, in: w) else {"
    check("such a view is passed over before a root is set, and the next view is looked at",
          (guard in fn,
           guard in fn and fn.index("guard let vc = sub.next as? UIViewController else { continue }")
           < fn.index(guard) < fn.index("w.rootViewController = vc"),
           guard in fn and "continue" in fn[fn.index(guard):fn.index(guard) + 160]),
          (True, True, True))
    check("...ahead of the test for a turn of the guest's own, which gives a view bounds",
          guard in fn and fn.index(guard) < fn.index("guard !carriesItsOwnTurn(sub) else {"), True)
    cut = src.find("private static func wouldBeStretchedOverASibling(")
    test = src[cut:src.find("\n    }\n", cut)] if cut >= 0 else ""
    check("a view the window's size, less a status bar, is adopted as before, either way round",
          ("let bar: CGFloat = 20.5" in test,
           "inside.width >= around.width - bar, inside.height >= around.height - bar" in test,
           "inside.width >= around.height - bar, inside.height >= around.width - bar" in test),
          (True, True, True))
    check("...and so is a smaller one with nothing of the guest's shown outside it",
          ("other !== sub, !other.isHidden, other.alpha > 0.01" in test,
           "!other.bounds.isEmpty" in test,
           "return !own.contains(other.frame)" in test,
           'name.hasPrefix("UITransitionView")' in test),
          (True, True, True, True))
    cut = src.find("private static func passOverItsOwnSize(")
    told = src[cut:src.find("\n    }\n", cut)] if cut >= 0 else ""
    check("the controller passed over is named in the log and told it appeared, once",
          ("guard !toldOwnSizes.contains(view) else { return }" in told,
           "is not made its window's root: its view is %@" in told,
           "controller.beginAppearanceTransition(true, animated: false)" in told,
           "view.frame =" in told or "view.bounds =" in told),
          (True, True, True, False))


@tier("anywhere")
def check_a_padded_image_with_no_alpha_is_made() -> None:
    """CGImageCreate with no alpha and a spare byte a pixel is asked again.

    The iPhone's Core Graphics took 32 bits of RGB with bitmap info 0 as RGB
    and a byte of padding; today's answers NULL for the pair. An engine that
    makes every frame that way and gives it to an image view showed nothing.
    The bridge is iPhone-only, so this reads the source.
    """
    print("\na padded image with no alpha is made")
    src = read_source("core/src/bridge/cg_bridge.mm")
    arm = src[src.index('if (sym == "_CGImageCreate") {'):]
    arm = arm[:arm.index("\n    }\n")]
    check("a refusal of no alpha with spare bits is asked again with the padding last",
          ("(info & kCGBitmapAlphaInfoMask) == kCGImageAlphaNone" in arm,
           "bpp > bpc * comps" in arm,
           "(info & ~kCGBitmapAlphaInfoMask) | kCGImageAlphaNoneSkipLast" in arm),
          (True, True, True))
    check("...only when the first answer was no image",
          "if (!made && provider && padded) {" in arm, True)
    check("...and an image still refused is said once a session",
          ("if (!image_refusal_said_) {" in arm,
           "bool image_refusal_said_ = false;" in read_source("core/include/ios32/cg_bridge.h")),
          (True, True))
