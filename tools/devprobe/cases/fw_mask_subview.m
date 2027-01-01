// A view that is another's mask and is made its subview as well. Today's UIKit raises for it
// ("Set `maskView` … to `nil` before adding it as a subview of …"). The cases ask what the
// guest's does: for each order of the two, by each send that puts a view in, and what is
// left of the mask and of the place afterwards.
#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSString *state(UIView *v, UIView *m) {
    UIView *in = m.superview;
    return [NSString stringWithFormat:@"in %@, mask %@, layer's %@, subviews %lu, sublayers %lu",
                                      !in ? @"none" : in == v ? @"it" : @"other", !v.maskView ? @"none" : v.maskView == m ? @"it" : @"other",
                                      !v.layer.mask ? @"none" : v.layer.mask == m.layer ? @"it" : @"other", (unsigned long)v.subviews.count,
                                      (unsigned long)v.layer.sublayers.count];
}

static void say(DPCase *c, const char *name, void (^how)(UIView *v, UIView *m, UIView *other, NSMutableArray *log)) {
    FWTry(c, name, ^{
      UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 60, 27)];
      UIView *m = [[UIView alloc] initWithFrame:CGRectMake(5, 5, 20, 10)];
      UIView *other = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 60, 27)];
      m.backgroundColor = [UIColor redColor];
      NSMutableArray *log = [NSMutableArray array];
      how(v, m, other, log);
      DPReport(c, name, YES, nil, DPJStr([log componentsJoinedByString:@"; "]));
    });
}

DP_CASE(fw_mask_subview, behaviour) {
    if (![UIView instancesRespondToSelector:@selector(setMaskView:)]) return DPSkip(c, "fw.mask", "no maskView");
    say(c, "fw.mask.then.add", ^(UIView *v, UIView *m, UIView *other, NSMutableArray *log) {
      v.maskView = m;
      [log addObject:state(v, m)];
      [v addSubview:m];
      [log addObject:state(v, m)];
      [m removeFromSuperview];
      [log addObject:state(v, m)];
      v.maskView = nil;
      [log addObject:state(v, m)];
    });
    say(c, "fw.mask.then.insert", ^(UIView *v, UIView *m, UIView *other, NSMutableArray *log) {
      v.maskView = m;
      [v insertSubview:m atIndex:0];
      [log addObject:state(v, m)];
      v.maskView = nil;
      [log addObject:state(v, m)];
    });
    say(c, "fw.mask.then.below", ^(UIView *v, UIView *m, UIView *other, NSMutableArray *log) {
      [v addSubview:other];
      v.maskView = m;
      [v insertSubview:m belowSubview:other];
      [log addObject:state(v, m)];
    });
    say(c, "fw.mask.then.another", ^(UIView *v, UIView *m, UIView *other, NSMutableArray *log) {
      v.maskView = m;
      [other addSubview:m];
      [log addObject:state(v, m)];
      [log addObject:[NSString stringWithFormat:@"other's subviews %lu", (unsigned long)other.subviews.count]];
    });
    say(c, "fw.mask.added.first", ^(UIView *v, UIView *m, UIView *other, NSMutableArray *log) {
      [v addSubview:m];
      v.maskView = m;
      [log addObject:state(v, m)];
      v.maskView = nil;
      [log addObject:state(v, m)];
    });
    say(c, "fw.mask.of.another", ^(UIView *v, UIView *m, UIView *other, NSMutableArray *log) {
      [other addSubview:m];
      v.maskView = m;
      [log addObject:state(v, m)];
      [log addObject:[NSString stringWithFormat:@"other's subviews %lu", (unsigned long)other.subviews.count]];
    });
    say(c, "fw.mask.twice", ^(UIView *v, UIView *m, UIView *other, NSMutableArray *log) {
      v.maskView = m;
      other.maskView = m;
      [log addObject:state(v, m)];
      [log addObject:state(other, m)];
    });
}
