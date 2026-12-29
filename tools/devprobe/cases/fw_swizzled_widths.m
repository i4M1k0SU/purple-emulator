// A framework method the app has put a function of its own in place of, called
// by the framework (device): whether what the caller passes and what the
// function answers get across. A CGFloat, an NSUInteger, a double, a long long
// and four CGFloats in a struct, each the setter's argument and the getter's
// answer, by each way an app has of doing it:
//
//   set        method_setImplementation, with a function
//   block      method_setImplementation, with imp_implementationWithBlock
//   replaced   class_replaceMethod, with the types method_getTypeEncoding gives
//   exchanged  method_exchangeImplementations, with a category's method
//   added      the same, with one class_addMethod put there under those types
//   below      class_addMethod to a subclass made at run time, under those types
//
// The caller is key-value coding, which calls the accessors itself. Each line
// says what the setter was told, what the original kept of it (the function
// passes it on), and what the caller had of the getter, which answers one more
// than the original does. Then the app's own two sends.
//
//   fw.widths.<property>.<way>
//   fw.widths.types.*    how the runtime spells the methods' types, and what a
//                        method signature says of them

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#import "fw_common.h"

static NSString *widthsTold;

static NSString *showFloat(CGFloat v) { return [NSString stringWithFormat:@"%g", v]; }
static NSString *showCount(NSUInteger v) { return [NSString stringWithFormat:@"%lu", (unsigned long)v]; }
static NSString *showDouble(double v) { return [NSString stringWithFormat:@"%.10g", v]; }
static NSString *showLong(int64_t v) { return [NSString stringWithFormat:@"%lld", v]; }
static NSString *showInsets(UIEdgeInsets v) {
    return [NSString stringWithFormat:@"%g %g %g %g", v.top, v.left, v.bottom, v.right];
}

static CGFloat moreFloat(CGFloat v) { return v + 1; }
static NSUInteger moreCount(NSUInteger v) { return v + 1; }
static double moreDouble(double v) { return v + 1; }
static int64_t moreLong(int64_t v) { return v + 1; }
static UIEdgeInsets moreInsets(UIEdgeInsets v) { return UIEdgeInsetsMake(v.top + 1, v.left + 1, v.bottom + 1, v.right + 1); }

typedef struct {
    const char *name;
    __unsafe_unretained Class cls;
    __unsafe_unretained NSString *key;
    SEL get, set, twin_get, twin_set;
    IMP get_fn, set_fn, get_twin_fn, set_twin_fn;
    id get_block, set_block;
    __unsafe_unretained id value;
    IMP *was_get, *was_set;
    NSString *(*sent)(id);
    NSString *(*kept)(id);
} DPWidth;

// One property: the functions put in place of its accessors, which go on to the
// IMPs kept in was_*, and the category's twins, which go on by sending
// themselves.
#define DP_WIDTH(tag_, class_, type_, get_, set_, show_, more_)                                                 \
    static IMP was_get_##tag_, was_set_##tag_;                                                                  \
    static type_ get_##tag_(id self, SEL _cmd) { return more_(((type_(*)(id, SEL))was_get_##tag_)(self, _cmd)); } \
    static void set_##tag_(id self, SEL _cmd, type_ v) {                                                        \
        widthsTold = show_(v);                                                                                  \
        ((void (*)(id, SEL, type_))was_set_##tag_)(self, _cmd, v);                                              \
    }                                                                                                           \
    @interface class_ (DPWidths##tag_)                                                                          \
    @end                                                                                                        \
    @implementation class_ (DPWidths##tag_)                                                                     \
    - (type_)dp_get_##tag_ { return more_([self dp_get_##tag_]); }                                              \
    - (void)dp_set_##tag_:(type_)v {                                                                            \
        widthsTold = show_(v);                                                                                  \
        [self dp_set_##tag_:v];                                                                                 \
    }                                                                                                           \
    @end                                                                                                        \
    static type_ twin_get_##tag_(id self, SEL _cmd) { return more_([(class_ *)self dp_get_##tag_]); }           \
    static void twin_set_##tag_(id self, SEL _cmd, type_ v) {                                                   \
        widthsTold = show_(v);                                                                                  \
        [(class_ *)self dp_set_##tag_:v];                                                                       \
    }                                                                                                           \
    static NSString *sent_##tag_(id it) { return show_([(class_ *)it get_]); }                                  \
    static id block_get_##tag_(void) {                                                                          \
        return ^type_(id self) { return more_(((type_(*)(id, SEL))was_get_##tag_)(self, @selector(get_))); };   \
    }                                                                                                           \
    static id block_set_##tag_(void) {                                                                          \
        return ^(id self, type_ v) {                                                                            \
            widthsTold = show_(v);                                                                              \
            ((void (*)(id, SEL, type_))was_set_##tag_)(self, @selector(set_:), v);                              \
        };                                                                                                      \
    }                                                                                                           \
    static void send_##tag_(id it, type_ v) { [(class_ *)it set_:v]; }                                          \
    static DPWidth width_##tag_(id boxed) {                                                                     \
        return (DPWidth){#tag_, [class_ class], @ #get_, @selector(get_), @selector(set_:),                     \
                         @selector(dp_get_##tag_), @selector(dp_set_##tag_:), (IMP)get_##tag_, (IMP)set_##tag_, \
                         (IMP)twin_get_##tag_, (IMP)twin_set_##tag_, block_get_##tag_(), block_set_##tag_(),    \
                         boxed, &was_get_##tag_, &was_set_##tag_, sent_##tag_, NULL};                           \
    }

DP_WIDTH(cgfloat, UILongPressGestureRecognizer, CGFloat, allowableMovement, setAllowableMovement, showFloat, moreFloat)
DP_WIDTH(count, UILongPressGestureRecognizer, NSUInteger, numberOfTapsRequired, setNumberOfTapsRequired, showCount, moreCount)
DP_WIDTH(real, UILongPressGestureRecognizer, CFTimeInterval, minimumPressDuration, setMinimumPressDuration, showDouble, moreDouble)
DP_WIDTH(wide, NSProgress, int64_t, totalUnitCount, setTotalUnitCount, showLong, moreLong)
DP_WIDTH(insets, UIButton, UIEdgeInsets, contentEdgeInsets, setContentEdgeInsets, showInsets, moreInsets)

static id widthsObject(Class cls) {
    if ([cls isSubclassOfClass:[UIButton class]]) return [[cls alloc] initWithFrame:CGRectMake(0, 0, 50, 50)];
    if ([cls isSubclassOfClass:[UIGestureRecognizer class]]) return [[cls alloc] initWithTarget:nil action:NULL];
    if ([cls isSubclassOfClass:[NSProgress class]]) return [[cls alloc] initWithParent:nil userInfo:nil];
    return [cls new];
}

static NSString *boxed(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return [NSString stringWithFormat:@"%.13g", [v doubleValue]];
    if ([v isKindOfClass:[NSValue class]]) return showInsets([v UIEdgeInsetsValue]);
    return @"none";
}

static void asked(DPCase *c, DPWidth w, const char *way, id it, void (^undo)(void), void (*send)(id, const void *),
                  const void *raw) {
    widthsTold = @"nothing";
    [it setValue:w.value forKey:w.key];
    NSString *const told = widthsTold;
    NSString *const had = boxed([it valueForKey:w.key]);
    widthsTold = @"nothing";
    send(it, raw);
    NSString *const sent_told = widthsTold;
    NSString *const sent_had = w.sent(it);
    if (undo) undo();
    NSString *const kept = undo ? boxed([it valueForKey:w.key]) : @"";
    char name[80];
    snprintf(name, sizeof name, "fw.widths.%s.%s", w.name, way);
    DPReport(c, name, YES, nil,
             DPJObject(@"told", DPJStr(told), @"had", DPJStr(had), @"told when sent", DPJStr(sent_told),
                       @"had when sent", DPJStr(sent_had), @"kept", DPJStr(kept), nil));
}

static void sendCgfloat(id it, const void *raw) { send_cgfloat(it, *(const CGFloat *)raw); }
static void sendCount(id it, const void *raw) { send_count(it, *(const NSUInteger *)raw); }
static void sendReal(id it, const void *raw) { send_real(it, *(const CFTimeInterval *)raw); }
static void sendWide(id it, const void *raw) { send_wide(it, *(const int64_t *)raw); }
static void sendInsets(id it, const void *raw) { send_insets(it, *(const UIEdgeInsets *)raw); }

static void everyWay(DPCase *c, DPWidth w, void (*send)(id, const void *), const void *raw) {
    const Method get = class_getInstanceMethod(w.cls, w.get), set = class_getInstanceMethod(w.cls, w.set);
    const char *const get_types = method_getTypeEncoding(get), *const set_types = method_getTypeEncoding(set);
    const Class cls = w.cls;

    *w.was_get = method_setImplementation(get, w.get_fn);
    *w.was_set = method_setImplementation(set, w.set_fn);
    asked(c, w, "set", widthsObject(cls), ^{
        method_setImplementation(get, *w.was_get);
        method_setImplementation(set, *w.was_set);
    }, send, raw);

    *w.was_get = method_setImplementation(get, imp_implementationWithBlock(w.get_block));
    *w.was_set = method_setImplementation(set, imp_implementationWithBlock(w.set_block));
    asked(c, w, "block", widthsObject(cls), ^{
        method_setImplementation(get, *w.was_get);
        method_setImplementation(set, *w.was_set);
    }, send, raw);

    *w.was_get = class_replaceMethod(cls, w.get, w.get_fn, get_types);
    *w.was_set = class_replaceMethod(cls, w.set, w.set_fn, set_types);
    asked(c, w, "replaced", widthsObject(cls), ^{
        class_replaceMethod(cls, w.get, *w.was_get, get_types);
        class_replaceMethod(cls, w.set, *w.was_set, set_types);
    }, send, raw);

    const Method twin_get = class_getInstanceMethod(cls, w.twin_get), twin_set = class_getInstanceMethod(cls, w.twin_set);
    void (^swap)(void) = ^{
        method_exchangeImplementations(get, twin_get);
        method_exchangeImplementations(set, twin_set);
    };
    swap();
    asked(c, w, "exchanged", widthsObject(cls), swap, send, raw);

    // Under names of their own, whose bodies are the category's twins' until
    // the exchange puts the framework's there.
    char name[80];
    snprintf(name, sizeof name, "dpAdded_get_%s", w.name);
    const SEL added_get = sel_registerName(name);
    snprintf(name, sizeof name, "dpAdded_set_%s:", w.name);
    const SEL added_set = sel_registerName(name);
    const BOOL put = class_addMethod(cls, added_get, w.get_fn, get_types) && class_addMethod(cls, added_set, w.set_fn, set_types);
    if (put) {
        const Method new_get = class_getInstanceMethod(cls, added_get), new_set = class_getInstanceMethod(cls, added_set);
        *w.was_get = method_getImplementation(get);
        *w.was_set = method_getImplementation(set);
        void (^back)(void) = ^{
            method_exchangeImplementations(get, new_get);
            method_exchangeImplementations(set, new_set);
        };
        back();
        asked(c, w, "added", widthsObject(cls), back, send, raw);
    }

    snprintf(name, sizeof name, "DPWidthsBelow_%s", w.name);
    const Class below = objc_allocateClassPair(cls, name, 0);
    if (below) {
        *w.was_get = method_getImplementation(get);
        *w.was_set = method_getImplementation(set);
        class_addMethod(below, w.get, w.get_fn, get_types);
        class_addMethod(below, w.set, w.set_fn, set_types);
        objc_registerClassPair(below);
        asked(c, w, "below", widthsObject(below), nil, send, raw);
    }
}

static NSString *typesOf(Class cls, SEL sel) {
    const Method m = class_getInstanceMethod(cls, sel);
    const char *const types = m ? method_getTypeEncoding(m) : NULL;
    return types ? DPJCStr(types) : @"null";
}

DP_CASE(fw_swizzled_widths, device) {
    FWTry(c, "fw.widths.types", ^{
        struct { __unsafe_unretained Class cls; SEL sel; } ask[] = {
            {[UILongPressGestureRecognizer class], @selector(allowableMovement)},
            {[UILongPressGestureRecognizer class], @selector(setAllowableMovement:)},
            {[UILongPressGestureRecognizer class], @selector(numberOfTapsRequired)},
            {[UILongPressGestureRecognizer class], @selector(setNumberOfTapsRequired:)},
            {[UILongPressGestureRecognizer class], @selector(minimumPressDuration)},
            {[UILongPressGestureRecognizer class], @selector(setMinimumPressDuration:)},
            {[NSProgress class], @selector(totalUnitCount)},
            {[NSProgress class], @selector(setTotalUnitCount:)},
            {[UIButton class], @selector(contentEdgeInsets)},
            {[UIButton class], @selector(setContentEdgeInsets:)},
            {[UIView class], @selector(initWithFrame:)},
            {[UIView class], @selector(isHidden)},
            {[UIView class], @selector(setHidden:)},
            {[NSString class], @selector(rangeOfString:options:)},
            {[NSString class], @selector(characterAtIndex:)},
            {[NSString class], @selector(getCharacters:range:)},
            {[NSObject class], @selector(performSelector:withObject:afterDelay:)},
            {object_getClass([UIView class]), @selector(animateWithDuration:delay:options:animations:completion:)},
        };
        for (size_t i = 0; i < sizeof ask / sizeof ask[0]; i++) {
            char name[120];
            snprintf(name, sizeof name, "fw.widths.types.%s", sel_getName(ask[i].sel));
            const Method m = class_getInstanceMethod(ask[i].cls, ask[i].sel);
            const struct objc_method_description *const d = m ? method_getDescription(m) : NULL;
            NSMethodSignature *const s = [ask[i].cls instanceMethodSignatureForSelector:ask[i].sel];
            char *const answer = m ? method_copyReturnType(m) : NULL;
            char *const first = m ? method_copyArgumentType(m, 2) : NULL;
            NSMutableString *const by_signature = [NSMutableString string];
            if (class_isMetaClass(ask[i].cls)) {
                [by_signature appendString:@"a class method"];
            } else if (s) {
                [by_signature appendFormat:@"%s", s.methodReturnType];
                for (NSUInteger a = 0; a < s.numberOfArguments; a++)
                    [by_signature appendFormat:@" %s", [s getArgumentTypeAtIndex:a]];
                [by_signature appendFormat:@", %lu of answer, %lu of frame", (unsigned long)s.methodReturnLength,
                                           (unsigned long)s.frameLength];
            }
            DPReport(c, name, YES, nil,
                     DPJObject(@"method", typesOf(ask[i].cls, ask[i].sel), @"description",
                               d && d->types ? DPJCStr(d->types) : @"null", @"answer", answer ? DPJCStr(answer) : @"null",
                               @"first", first ? DPJCStr(first) : @"null", @"signature", DPJStr(by_signature), nil));
            free(answer);
            free(first);
        }
        const struct objc_method_description d =
            protocol_getMethodDescription(@protocol(UITableViewDelegate), @selector(tableView:heightForRowAtIndexPath:), NO, YES);
        DPReport(c, "fw.widths.types.protocol", YES, nil, d.types ? DPJCStr(d.types) : @"null");
    });
    FWTry(c, "fw.widths.cgfloat", ^{
        const CGFloat v = 7.25;
        everyWay(c, width_cgfloat(@12.5), sendCgfloat, &v);
    });
    FWTry(c, "fw.widths.count", ^{
        const NSUInteger v = 4;
        everyWay(c, width_count(@3), sendCount, &v);
    });
    FWTry(c, "fw.widths.real", ^{
        const CFTimeInterval v = 2.125;
        everyWay(c, width_real(@1.1), sendReal, &v);
    });
    FWTry(c, "fw.widths.wide", ^{
        const int64_t v = 0x123456789ALL;
        everyWay(c, width_wide(@0x1122334455LL), sendWide, &v);
    });
    FWTry(c, "fw.widths.insets", ^{
        const UIEdgeInsets v = UIEdgeInsetsMake(5, 6, 7, 8);
        everyWay(c, width_insets([NSValue valueWithUIEdgeInsets:UIEdgeInsetsMake(1, 2, 3, 4)]), sendInsets, &v);
    });
}
