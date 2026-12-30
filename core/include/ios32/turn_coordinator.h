// The launcher's part of a turn told to an app linked against iOS 8 or later: made and run
// by core/host/guest_runtime/runtime_rotation.mm, implemented in
// core/src/bridge/objc_bridge/standins_turn_coordinator.mm.
#pragma once

#import <UIKit/UIKit.h>

// The transition coordinator of a turn the launcher tells one window's controllers of, and
// who is told what. Since iOS 8 a controller hears the size its view is given, by
// -viewWillTransitionToSize:withTransitionCoordinator:, in place of the three messages
// about the orientation, and UIKit's own of that method is what tells everyone below it:
// one that does not have it hears the three where its view is in a window, and then its
// children and what it presents are asked the same way; one that has it and does not call
// super keeps the turn from all of them. What was asked to run beside the turn, and after
// it, and the second and third of the three messages come in the order they were asked for
// and told. Main thread only. See docs/uikit.md, "A device turned after the launch".
@interface Ios32TurnCoordinator : NSObject <UIViewControllerTransitionCoordinator>
// `size` is the window's as the turn leaves it, in the guest's points.
- (instancetype)initForWindow:(UIWindow*)window
                         size:(CGSize)size
                         from:(long)from
                           to:(long)to
                     duration:(double)duration;
// The three moments of the turn at which its controllers hear of it.
- (void)ios32Begins;
- (void)ios32RunsBeside;
- (void)ios32Ends;
// What UIKit's own of the two methods does for `controller`, reached by its call to super.
- (void)ios32TellsAsUIKit:(UIViewController*)controller size:(CGSize)size;
- (void)ios32TellsAsUIKit:(UIViewController*)controller traits:(UITraitCollection*)traits;
@end
