// Which of a subclass's overrides UIKit's own setters call back into. A guest
// overrides -setNeedsLayout and sets a property of the view inside it: where
// that setter answers with another -setNeedsLayout, the two call each other
// for ever.
//
//   fw.callsback.<class>.<setter>   the overrides called while the setter ran,
//                                   in order: setNeedsLayout,
//                                   setNeedsDisplay, layoutIfNeeded,
//                                   sizeToFit, setFrame:, setBounds:,
//                                   setCenter:, setHidden:,
//                                   invalidateIntrinsicContentSize
//
// Each on a view out of any window, laid out once before. A setter is asked
// with a value that changes something, and `again` with the one it has.

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#import "fw_common.h"

static NSMutableArray *gHeard;

static void FWHear(NSString *name) {
    [gHeard addObject:name];
}

// A subclass of `cls` whose overrides are heard and passed on.
static Class FWHeardSubclass(Class cls) {
    NSString *name = [@"DPHeard" stringByAppendingString:NSStringFromClass(cls)];
    Class made = NSClassFromString(name);
    if (made) return made;
    made = objc_allocateClassPair(cls, name.UTF8String, 0);
    for (NSString *n in @[ @"setNeedsLayout", @"setNeedsDisplay", @"layoutIfNeeded", @"sizeToFit",
                           @"invalidateIntrinsicContentSize" ]) {
        const SEL sel = NSSelectorFromString(n);
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) continue;
        void (*was)(id, SEL) = (void (*)(id, SEL))method_getImplementation(m);
        class_addMethod(made, sel, imp_implementationWithBlock(^(id me) {
            FWHear(n);
            was(me, sel);
        }), method_getTypeEncoding(m));
    }
#define DP_HEAR(type, setter)                                                                       \
    {                                                                                               \
        const SEL sel = @selector(setter);                                                          \
        Method m = class_getInstanceMethod(cls, sel);                                               \
        void (*was)(id, SEL, type) = (void (*)(id, SEL, type))method_getImplementation(m);          \
        class_addMethod(made, sel, imp_implementationWithBlock(^(id me, type v) {                   \
            FWHear(NSStringFromSelector(sel));                                                      \
            was(me, sel, v);                                                                        \
        }), method_getTypeEncoding(m));                                                             \
    }
    DP_HEAR(CGRect, setFrame:)
    DP_HEAR(CGRect, setBounds:)
    DP_HEAR(CGPoint, setCenter:)
    DP_HEAR(BOOL, setHidden:)
#undef DP_HEAR
    objc_registerClassPair(made);
    return made;
}

DP_CASE(fw_calls_back, device) {
    void (^ask)(id, NSString *, void (^)(void)) = ^(id view, NSString *what, void (^set)(void)) {
        NSString *cls = [NSStringFromClass([view class]) substringFromIndex:7];
        NSString *name = [NSString stringWithFormat:@"fw.callsback.%@.%@", cls, what];
        FWTry(c, name.UTF8String, ^{
            gHeard = [NSMutableArray array];
            set();
            NSString *heard = [gHeard componentsJoinedByString:@", "];
            DPReport(c, name.UTF8String, NO, nil, DPJStr(heard));
        });
    };
    id (^make)(Class) = ^id(Class cls) {
        UIView *v = [[FWHeardSubclass(cls) alloc] initWithFrame:CGRectMake(10, 10, 120, 40)];
        [v layoutIfNeeded];
        return v;
    };

    UIView *plain = make([UIView class]);
    UIImage *image = nil;
    UIGraphicsBeginImageContext(CGSizeMake(20, 10));
    image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    void (^ofAnyView)(UIView *) = ^(UIView *v) {
        ask(v, @"setFrame:moved", ^{ v.frame = CGRectOffset(v.frame, 5, 5); });
        ask(v, @"setFrame:sized", ^{ v.frame = CGRectMake(10, 10, 140, 50); });
        ask(v, @"setFrame:again", ^{ v.frame = v.frame; });
        ask(v, @"setBounds:sized", ^{ v.bounds = CGRectMake(0, 0, 150, 60); });
        ask(v, @"setCenter:", ^{ v.center = CGPointMake(100, 100); });
        ask(v, @"setTransform:", ^{ v.transform = CGAffineTransformMakeRotation(1); });
        ask(v, @"setTransform:identity", ^{ v.transform = CGAffineTransformIdentity; });
        ask(v, @"setHidden:", ^{ v.hidden = YES; });
        ask(v, @"setAlpha:", ^{ v.alpha = 0.5; });
        ask(v, @"setBackgroundColor:", ^{ v.backgroundColor = [UIColor redColor]; });
        ask(v, @"setOpaque:", ^{ v.opaque = !v.opaque; });
        ask(v, @"setContentMode:", ^{ v.contentMode = UIViewContentModeRedraw; });
        ask(v, @"setClipsToBounds:", ^{ v.clipsToBounds = YES; });
        ask(v, @"setUserInteractionEnabled:", ^{ v.userInteractionEnabled = !v.userInteractionEnabled; });
        ask(v, @"setTag:", ^{ v.tag = 7; });
        ask(v, @"setNeedsLayout", ^{ [v setNeedsLayout]; });
        ask(v, @"setNeedsDisplay", ^{ [v setNeedsDisplay]; });
        ask(v, @"layoutIfNeeded", ^{ [v layoutIfNeeded]; });
        ask(v, @"sizeToFit", ^{ [v sizeToFit]; });
        ask(v, @"addSubview:", ^{ [v addSubview:[[UIView alloc] initWithFrame:CGRectMake(0, 0, 5, 5)]]; });
    };
    ofAnyView(plain);

    UILabel *label = make([UILabel class]);
    ask(label, @"setText:", ^{ label.text = @"Loading"; });
    ask(label, @"setText:again", ^{ label.text = @"Loading"; });
    ask(label, @"setText:other", ^{ label.text = @"Loading..."; });
    ask(label, @"setFont:", ^{ label.font = [UIFont systemFontOfSize:20]; });
    ask(label, @"setFont:again", ^{ label.font = [UIFont systemFontOfSize:20]; });
    ask(label, @"setFont:other", ^{ label.font = [UIFont boldSystemFontOfSize:14]; });
    ask(label, @"setTextColor:", ^{ label.textColor = [UIColor redColor]; });
    ask(label, @"setTextAlignment:", ^{ label.textAlignment = NSTextAlignmentCenter; });
    ask(label, @"setLineBreakMode:", ^{ label.lineBreakMode = NSLineBreakByWordWrapping; });
    ask(label, @"setNumberOfLines:", ^{ label.numberOfLines = 3; });
    ask(label, @"setAdjustsFontSizeToFitWidth:", ^{ label.adjustsFontSizeToFitWidth = YES; });
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    ask(label, @"setMinimumFontSize:", ^{ label.minimumFontSize = 8; });
#pragma clang diagnostic pop
    ask(label, @"setShadowColor:", ^{ label.shadowColor = [UIColor blackColor]; });
    ask(label, @"setShadowOffset:", ^{ label.shadowOffset = CGSizeMake(2, 2); });
    ask(label, @"setHighlighted:", ^{ label.highlighted = YES; });
    ask(label, @"setEnabled:", ^{ label.enabled = NO; });
    ask(label, @"setHighlightedTextColor:", ^{ label.highlightedTextColor = [UIColor blueColor]; });
    ask(label, @"setMinimumScaleFactor:", ^{ label.minimumScaleFactor = 0.5; });
    ask(label, @"setBaselineAdjustment:", ^{ label.baselineAdjustment = UIBaselineAdjustmentAlignCenters; });
    ask(label, @"setPreferredMaxLayoutWidth:", ^{ label.preferredMaxLayoutWidth = 60; });
    ask(label, @"setAttributedText:", ^{ label.attributedText = [[NSAttributedString alloc] initWithString:@"Done"]; });
    // Each once more with the value it has.
    ask(label, @"setTextColor:again", ^{ label.textColor = label.textColor; });
    ask(label, @"setTextAlignment:again", ^{ label.textAlignment = label.textAlignment; });
    ask(label, @"setLineBreakMode:again", ^{ label.lineBreakMode = label.lineBreakMode; });
    ask(label, @"setNumberOfLines:again", ^{ label.numberOfLines = label.numberOfLines; });
    ask(label, @"setShadowColor:again", ^{ label.shadowColor = label.shadowColor; });
    ask(label, @"setShadowOffset:again", ^{ label.shadowOffset = label.shadowOffset; });
    ask(label, @"setHighlighted:again", ^{ label.highlighted = label.highlighted; });
    ask(label, @"setEnabled:again", ^{ label.enabled = label.enabled; });
    ask(label, @"setMinimumScaleFactor:again", ^{ label.minimumScaleFactor = label.minimumScaleFactor; });
    ask(label, @"setBaselineAdjustment:again", ^{ label.baselineAdjustment = label.baselineAdjustment; });
    ask(label, @"setAttributedText:again", ^{ label.attributedText = label.attributedText; });
    ask(label, @"setText:nil", ^{ label.text = nil; });
    ask(label, @"setText:nilagain", ^{ label.text = nil; });
    ofAnyView(label);

    UIButton *button = make([UIButton class]);
    ask(button, @"setTitle:", ^{ [button setTitle:@"Play" forState:UIControlStateNormal]; });
    ask(button, @"setTitle:other", ^{ [button setTitle:@"Stop" forState:UIControlStateNormal]; });
    ask(button, @"setTitleColor:", ^{ [button setTitleColor:[UIColor redColor] forState:UIControlStateNormal]; });
    ask(button, @"setImage:", ^{ [button setImage:image forState:UIControlStateNormal]; });
    ask(button, @"setBackgroundImage:", ^{ [button setBackgroundImage:image forState:UIControlStateNormal]; });
    ask(button, @"titleLabel", ^{ (void)button.titleLabel; });
    ask(button, @"titleLabel.setFont:", ^{ button.titleLabel.font = [UIFont systemFontOfSize:20]; });
    ask(button, @"setTitleEdgeInsets:", ^{ button.titleEdgeInsets = UIEdgeInsetsMake(1, 2, 3, 4); });
    ask(button, @"setContentHorizontalAlignment:",
        ^{ button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft; });
    ask(button, @"setHighlighted:", ^{ button.highlighted = YES; });
    ask(button, @"setSelected:", ^{ button.selected = YES; });
    ask(button, @"setEnabled:", ^{ button.enabled = NO; });
    ofAnyView(button);

    UIImageView *picture = make([UIImageView class]);
    ask(picture, @"setImage:", ^{ picture.image = image; });
    ask(picture, @"setImage:nil", ^{ picture.image = nil; });
    ask(picture, @"setHighlightedImage:", ^{ picture.highlightedImage = image; });
    ask(picture, @"setHighlighted:", ^{ picture.highlighted = YES; });
    ofAnyView(picture);

    UITextField *field = make([UITextField class]);
    ask(field, @"setText:", ^{ field.text = @"name"; });
    ask(field, @"setFont:", ^{ field.font = [UIFont systemFontOfSize:20]; });
    ask(field, @"setTextColor:", ^{ field.textColor = [UIColor redColor]; });
    ask(field, @"setPlaceholder:", ^{ field.placeholder = @"who"; });
    ask(field, @"setBorderStyle:", ^{ field.borderStyle = UITextBorderStyleRoundedRect; });
    ask(field, @"setTextAlignment:", ^{ field.textAlignment = NSTextAlignmentCenter; });
    ask(field, @"setSecureTextEntry:", ^{ field.secureTextEntry = YES; });

    UITextView *text = make([UITextView class]);
    ask(text, @"setText:", ^{ text.text = @"a line\nand another"; });
    ask(text, @"setFont:", ^{ text.font = [UIFont systemFontOfSize:20]; });
    ask(text, @"setTextColor:", ^{ text.textColor = [UIColor redColor]; });

    UIScrollView *scroll = make([UIScrollView class]);
    ask(scroll, @"setContentSize:", ^{ scroll.contentSize = CGSizeMake(400, 400); });
    ask(scroll, @"setContentOffset:", ^{ scroll.contentOffset = CGPointMake(20, 20); });
    ask(scroll, @"setContentInset:", ^{ scroll.contentInset = UIEdgeInsetsMake(1, 2, 3, 4); });
    ofAnyView(scroll);
}
