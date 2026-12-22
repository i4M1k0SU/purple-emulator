// Widths across the boundary, of returns: a CGFloat comes back in r0 as a
// float's bits under the armv7 calling convention, and an NSTimeInterval in
// r0 and r1 as a double's. Each is read twice, through a call typed to return
// the raw registers and through the typed property.

#import <SpriteKit/SpriteKit.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"

DP_CASE(layout_constraint_constant, abi) {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 100, 100)];
    NSLayoutConstraint *k = [NSLayoutConstraint constraintWithItem:v
                                                         attribute:NSLayoutAttributeWidth
                                                         relatedBy:NSLayoutRelationEqual
                                                            toItem:nil
                                                         attribute:NSLayoutAttributeNotAnAttribute
                                                        multiplier:1
                                                          constant:20];
    uint32_t raw = ((uint32_t (*)(id, SEL))objc_msgSend)(k, @selector(constant));
    CGFloat typed = k.constant;
    DPReport(c, "NSLayoutConstraint.constraintWithItem:...constant:20.constant", typed == 20,
             DPHex(&raw, 4),
             DPJObject(@"r0", DPJHex32(raw), @"constant", DPJDouble(typed),
                       @"multiplier", DPJDouble(k.multiplier), nil));
}

// SpriteKit is linked weakly: a system without it has no class, and the case
// says so rather than the app failing to start.
DP_CASE(spritekit_action_duration, abi) {
    const char *name = "SKAction.moveByX:10y:20duration:0.5.duration";
    if (![SKAction class]) {
        DPSkip(c, name, "SpriteKit is not on this system");
        return;
    }
    SKAction *a = [SKAction moveByX:10 y:20 duration:0.5];
    uint64_t raw = ((uint64_t (*)(id, SEL))objc_msgSend)(a, @selector(duration));
    NSTimeInterval typed = a.duration;
    DPReport(c, name, typed == 0.5, DPHex(&raw, 8),
             DPJObject(@"r0r1", DPJHex64(raw), @"duration", DPJDouble(typed), nil));
}
