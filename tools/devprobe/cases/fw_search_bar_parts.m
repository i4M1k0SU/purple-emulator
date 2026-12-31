// The views a UISearchBar says it has, which apps take apart to give it a look of their own
// (device).
//   fw.searchbar.<what>.<when>   <what> is "plain", "cancel" (its Cancel button shown),
//                                "scope" (two scope buttons) or "both"; <when> is "made",
//                                before it is in a window, or "shown"
//   fw.searchbar.superviews      whose subview the text field is, and the background
//   fw.searchbar.insert.<how>    a view of the app's put in by -insertSubview:atIndex: with 1,
//                                below or above the text field, by -addSubview:, or into the
//                                back: the list, and what is drawn over it
//   fw.searchbar.taken           the first view of the list taken out, and laid out again
//   fw.searchbar.ground.<how>    the background hidden, made clear, taken out, or taken out
//                                and put back, then the bar laid out: what it is then
//   fw.searchbar.typed           a letter put into the field that was found so
// A list is told by the classes' names, each with what is in it in brackets where that is
// not the field or the button, whose own insides are nobody's business.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface PartsOwnView : UIView
@end
@implementation PartsOwnView
@end

static NSString *parts(UIView *v) {
    NSMutableArray *const said = [NSMutableArray array];
    for (UIView *s in v.subviews) {
        NSString *const name = [s isKindOfClass:[UITextField class]]          ? @"the field"
                               : [s isKindOfClass:[UIButton class]]           ? @"a button"
                               : [s isKindOfClass:[UISegmentedControl class]] ? @"the scopes"
                               : [s isKindOfClass:[PartsOwnView class]]       ? @"mine"
                                                                              : NSStringFromClass(s.class);
        const BOOL whole = [s isKindOfClass:[UIControl class]] || !s.subviews.count || ![name hasPrefix:@"UIView"];
        [said addObject:whole ? name : [NSString stringWithFormat:@"%@ [%@]", name, parts(s)]];
    }
    return [said componentsJoinedByString:@", "];
}

static UITextField *fieldIn(UIView *v) {
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:[UITextField class]]) return (UITextField *)s;
        UITextField *const inside = fieldIn(s);
        if (inside) return inside;
    }
    return nil;
}

static UISearchBar *barOf(NSString *what) {
    UISearchBar *const bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 60, 320, 44)];
    if ([what isEqualToString:@"cancel"] || [what isEqualToString:@"both"]) bar.showsCancelButton = YES;
    if ([what isEqualToString:@"scope"] || [what isEqualToString:@"both"]) {
        bar.scopeButtonTitles = @[ @"One", @"Two" ];
        bar.showsScopeBar = YES;
        [bar sizeToFit];
    }
    return bar;
}

// What of the bar's lies over a view: the field, the background, both or nothing, by the
// order the two are drawn in.
static NSString *over(UIView *mine, UIView *other) {
    if (!mine.superview || !other) return @"not in it";
    NSMutableArray *const up = [NSMutableArray array];
    for (UIView *v = mine; v; v = v.superview) [up addObject:v];
    UIView *below = other;
    while (below && ![up containsObject:below.superview]) below = below.superview;
    if (!below) return @"elsewhere";
    UIView *const top = up[[up indexOfObject:below.superview] - 1];
    NSArray *const both = below.superview.subviews;
    return [both indexOfObject:below] > [both indexOfObject:top] ? @"over it" : @"under it";
}

DP_CASE(fw_search_bar_parts, device) {
    UIWindow *const window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.rootViewController = [UIViewController new];
    [window makeKeyAndVisible];
    UIView *const page = window.rootViewController.view;
    DPAfter(c, 0.5, ^{
        for (NSString *what in @[ @"plain", @"cancel", @"scope", @"both" ]) {
            UISearchBar *const bar = barOf(what);
            DPReport(c, [NSString stringWithFormat:@"fw.searchbar.%@.made", what].UTF8String, YES, nil, DPJStr(parts(bar)));
            [page addSubview:bar];
            [page layoutIfNeeded];
            DPReport(c, [NSString stringWithFormat:@"fw.searchbar.%@.shown", what].UTF8String, YES, nil, DPJStr(parts(bar)));
            [bar removeFromSuperview];
        }
        UISearchBar *const bar = barOf(@"plain");
        [page addSubview:bar];
        [page layoutIfNeeded];
        UITextField *const field = fieldIn(bar);
        DPReport(c, "fw.searchbar.superviews", YES, nil,
                 DPJStr([NSString stringWithFormat:@"the field's %@, the bar's own %d; the first's the bar %d", NSStringFromClass(field.superview.class),
                                                   field.superview == bar, [bar.subviews.firstObject superview] == bar]));
        for (NSString *how in @[ @"index1", @"below", @"above", @"added", @"back" ]) {
            UISearchBar *const one = barOf(@"cancel");
            [page addSubview:one];
            [page layoutIfNeeded];
            UITextField *const its = fieldIn(one);
            UIView *const ground = one.subviews.firstObject.subviews.count ? one.subviews.firstObject.subviews.firstObject : one.subviews.firstObject;
            PartsOwnView *const mine = [[PartsOwnView alloc] initWithFrame:one.bounds];
            NSString *raised = @"";
            @try {
                if ([how isEqualToString:@"index1"]) [one insertSubview:mine atIndex:1];
                if ([how isEqualToString:@"below"]) [one insertSubview:mine belowSubview:its];
                if ([how isEqualToString:@"above"]) [one insertSubview:mine aboveSubview:its];
                if ([how isEqualToString:@"added"]) [one addSubview:mine];
                if ([how isEqualToString:@"back"]) {
                    [one addSubview:mine];
                    [one sendSubviewToBack:mine];
                }
            } @catch (NSException *e) { raised = [@" raised " stringByAppendingString:e.name]; }
            [page setNeedsLayout];
            [one setNeedsLayout];
            [page layoutIfNeeded];
            DPReport(c, [NSString stringWithFormat:@"fw.searchbar.insert.%@", how].UTF8String, YES, nil,
                     DPJStr([NSString stringWithFormat:@"%@; the field %@, the background %@, its superview the bar %d%@", parts(one), over(mine, its),
                                                       over(mine, ground), mine.superview == one, raised]));
            [one removeFromSuperview];
        }
        for (NSString *how in @[ @"hidden", @"clear", @"out", @"backin" ]) {
            UISearchBar *const one = barOf(@"cancel");
            [page addSubview:one];
            [page layoutIfNeeded];
            UIView *const first = one.subviews.firstObject;
            UIView *const ground = first.subviews.count ? first.subviews.firstObject : first;
            UIView *const in = ground.superview;
            if ([how isEqualToString:@"hidden"]) ground.hidden = YES;
            if ([how isEqualToString:@"clear"]) ground.alpha = 0;
            if ([how isEqualToString:@"out"] || [how isEqualToString:@"backin"]) [ground removeFromSuperview];
            if ([how isEqualToString:@"backin"]) [in insertSubview:ground atIndex:0];
            [one setNeedsLayout];
            [page layoutIfNeeded];
            one.text = @"x";
            one.showsCancelButton = NO;
            [page layoutIfNeeded];
            DPReport(c, [NSString stringWithFormat:@"fw.searchbar.ground.%@", how].UTF8String, YES, nil,
                     DPJStr([NSString stringWithFormat:@"%@; hidden %d, alpha %g, superview %@, window %d", parts(one), ground.hidden, ground.alpha,
                                                       ground.superview == in ? @"as before" : ground.superview ? @"another" : @"none", ground.window != nil]));
            [one removeFromSuperview];
        }
        [bar.subviews.firstObject removeFromSuperview];
        [bar setNeedsLayout];
        [page layoutIfNeeded];
        DPReport(c, "fw.searchbar.taken", YES, nil, DPJStr(parts(bar)));
        [bar removeFromSuperview];
        UISearchBar *const typed = barOf(@"plain");
        [page addSubview:typed];
        [typed becomeFirstResponder];
        [fieldIn(typed) insertText:@"a"];
        DPReport(c, "fw.searchbar.typed", YES, nil, DPJStr([NSString stringWithFormat:@"'%@', the bar '%@'", fieldIn(typed).text, typed.text]));
    });
    DPAfter(c, 1.5, ^{
        window.hidden = YES;
        DPReport(c, "fw.searchbar.over", YES, nil, @"true");
    });
}
