// An invocation the app makes or is handed, of methods that take and answer a
// CGFloat, an NSUInteger, a double, a long long, a BOOL and a struct of
// CGFloats (device): what its signature says of each type, and whether a value
// put in with -setArgument:atIndex: reaches the method and a value read with
// -getReturnValue: and -getArgument:atIndex: is the method's and the caller's.
// Every read is into a cell of 0xA5 bytes, so that a line says how many bytes
// were written as well.
//
//   fw.inv.<property>.<signature>.<way>
//     the signature  asked      -methodSignatureForSelector:
//                    method     +signatureWithObjCTypes: of method_getTypeEncoding
//                    spelled    the same of the app's own @encode
//     the way        invoke     -invoke
//                    target     -invokeWithTarget:
//                    main       -performSelectorOnMainThread: of -invoke, and
//                               read afterwards
//   fw.inv.forwarded.*   what -forwardInvocation: is handed, by the app's own
//                        send and by key-value coding's

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "fw_common.h"

static NSString *cell(const void *bytes, const char *type) {
    const uint8_t *const b = bytes;
    size_t wrote = 32;
    while (wrote && b[wrote - 1] == 0xA5) wrote--;
    NSString *value = @"?";
    if (type[0] == 'f') {
        float v;
        memcpy(&v, b, sizeof v);
        value = [NSString stringWithFormat:@"%g", v];
    } else if (type[0] == 'd') {
        double v;
        memcpy(&v, b, sizeof v);
        value = [NSString stringWithFormat:@"%.10g", v];
    } else if (type[0] == 'q') {
        int64_t v;
        memcpy(&v, b, sizeof v);
        value = [NSString stringWithFormat:@"%lld", v];
    } else if (type[0] == 'I' || type[0] == 'i') {
        uint32_t v;
        memcpy(&v, b, sizeof v);
        value = [NSString stringWithFormat:@"%u", v];
    } else if (type[0] == 'c') {
        value = [NSString stringWithFormat:@"%d", (signed char)b[0]];
    } else if (type[0] == '{') {
        float v[4];
        memcpy(v, b, sizeof v);
        value = [NSString stringWithFormat:@"%g %g %g %g", v[0], v[1], v[2], v[3]];
    }
    // The last bytes may be 0xA5 themselves in no value asked here.
    return [NSString stringWithFormat:@"%@ in %lu", value, (unsigned long)wrote];
}

static NSString *said(NSMethodSignature *s) {
    if (!s) return @"none";
    NSMutableString *const out = [NSMutableString stringWithFormat:@"%s", s.methodReturnType];
    for (NSUInteger a = 0; a < s.numberOfArguments; a++) [out appendFormat:@" %s", [s getArgumentTypeAtIndex:a]];
    [out appendFormat:@", %lu", (unsigned long)s.methodReturnLength];
    return out;
}

typedef struct {
    const char *name;
    SEL get, set;
    const char *type, *get_types, *set_types;
    const void *value;
} DPInv;

static void ask(DPCase *c, id it, DPInv p) {
    const Method get = class_getInstanceMethod([it class], p.get), set = class_getInstanceMethod([it class], p.set);
    NSMethodSignature *const sets[] = {[it methodSignatureForSelector:p.set],
                                       [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(set)],
                                       [NSMethodSignature signatureWithObjCTypes:p.set_types]};
    NSMethodSignature *const gets[] = {[it methodSignatureForSelector:p.get],
                                       [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(get)],
                                       [NSMethodSignature signatureWithObjCTypes:p.get_types]};
    static const char *const signatures[] = {"asked", "method", "spelled"}, *const ways[] = {"invoke", "target", "main"};
    for (int s = 0; s < 3; s++) {
        for (int w = 0; w < 3; w++) {
            uint8_t zero[32] = {0}, back[32], answer[32];
            memset(back, 0xA5, sizeof back);
            memset(answer, 0xA5, sizeof answer);
            // What was there before is not what is read afterwards.
            NSInvocation *const clear = [NSInvocation invocationWithMethodSignature:sets[0]];
            clear.selector = p.set;
            [clear setArgument:zero atIndex:2];
            [clear invokeWithTarget:it];

            NSInvocation *const in = [NSInvocation invocationWithMethodSignature:sets[s]];
            NSInvocation *const out = [NSInvocation invocationWithMethodSignature:gets[s]];
            in.selector = p.set;
            [in setArgument:(void *)p.value atIndex:2];
            [in getArgument:back atIndex:2];
            out.selector = p.get;
            if (w == 1) {
                [in invokeWithTarget:it];
                [out invokeWithTarget:it];
            } else {
                in.target = it;
                out.target = it;
                if (w == 0) {
                    [in invoke];
                    [out invoke];
                } else {
                    [in performSelectorOnMainThread:@selector(invoke) withObject:nil waitUntilDone:YES];
                    [out performSelectorOnMainThread:@selector(invoke) withObject:nil waitUntilDone:YES];
                }
            }
            [out getReturnValue:answer];
            id by_key = [it valueForKey:NSStringFromSelector(p.get)];
            char name[90];
            snprintf(name, sizeof name, "fw.inv.%s.%s.%s", p.name, signatures[s], ways[w]);
            DPReport(c, name, YES, nil,
                     DPJObject(@"put", DPJStr(cell(back, p.type)), @"answered", DPJStr(cell(answer, p.type)), @"kept",
                               FWJMasked([by_key description]), nil));
        }
        char name[90];
        snprintf(name, sizeof name, "fw.inv.%s.%s.types", p.name, signatures[s]);
        DPReport(c, name, YES, nil, DPJObject(@"get", DPJStr(said(gets[s])), @"set", DPJStr(said(sets[s])), nil));
    }
}

// An object that has none of the methods and forwards them.
@interface DPForwards : NSProxy {
    id to_;
    NSMutableArray *heard_;
}
- (id)initWithTarget:(id)to heard:(NSMutableArray *)heard;
@end

@implementation DPForwards
- (id)initWithTarget:(id)to heard:(NSMutableArray *)heard {
    to_ = to;
    heard_ = heard;
    return self;
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel { return [to_ methodSignatureForSelector:sel]; }
- (void)forwardInvocation:(NSInvocation *)invocation {
    NSMethodSignature *const s = invocation.methodSignature;
    if (s.numberOfArguments > 2) {
        uint8_t bytes[32];
        memset(bytes, 0xA5, sizeof bytes);
        [invocation getArgument:bytes atIndex:2];
        [heard_ addObject:[NSString stringWithFormat:@"%@: %@, %@", NSStringFromSelector(invocation.selector), said(s),
                                                     cell(bytes, [s getArgumentTypeAtIndex:2])]];
    } else {
        [heard_ addObject:[NSString stringWithFormat:@"%@: %@", NSStringFromSelector(invocation.selector), said(s)]];
    }
    [invocation invokeWithTarget:to_];
}
@end

DP_CASE(fw_invocation_widths, device) {
    UILongPressGestureRecognizer *const press = [[UILongPressGestureRecognizer alloc] initWithTarget:nil action:NULL];
    NSProgress *const progress = [[NSProgress alloc] initWithParent:nil userInfo:nil];
    UIButton *const button = [[UIButton alloc] initWithFrame:CGRectMake(0, 0, 50, 50)];
    const CGFloat movement = 12.5;
    const NSUInteger taps = 3;
    const CFTimeInterval lasts = 1.1;
    const int64_t units = 0x1122334455LL;
    const BOOL yes = YES;
    const UIEdgeInsets insets = UIEdgeInsetsMake(1, 2, 3, 4);

#define DP_INV(object_, tag_, get_, set_, type_, value_)                                                          \
    FWTry(c, "fw.inv." #tag_, ^{                                                                                  \
        static char get_types[80], set_types[80];                                                                 \
        snprintf(get_types, sizeof get_types, "%s@:", @encode(type_));                                            \
        snprintf(set_types, sizeof set_types, "v@:%s", @encode(type_));                                           \
        ask(c, object_, (DPInv){#tag_, @selector(get_), @selector(set_:), @encode(type_), get_types, set_types, &value_}); \
    })
    DP_INV(press, cgfloat, allowableMovement, setAllowableMovement, CGFloat, movement);
    DP_INV(press, count, numberOfTapsRequired, setNumberOfTapsRequired, NSUInteger, taps);
    DP_INV(press, real, minimumPressDuration, setMinimumPressDuration, CFTimeInterval, lasts);
    DP_INV(progress, wide, totalUnitCount, setTotalUnitCount, int64_t, units);
    DP_INV(button, flag, clipsToBounds, setClipsToBounds, BOOL, yes);
    DP_INV(button, insets, contentEdgeInsets, setContentEdgeInsets, UIEdgeInsets, insets);

    FWTry(c, "fw.inv.forwarded", ^{
        NSMutableArray *const heard = [NSMutableArray array];
        id const fwd = [[DPForwards alloc] initWithTarget:press heard:heard];
        id const fwd_progress = [[DPForwards alloc] initWithTarget:progress heard:heard];
        id const fwd_button = [[DPForwards alloc] initWithTarget:button heard:heard];
        ((UILongPressGestureRecognizer *)fwd).allowableMovement = 7.25;
        const CGFloat m = ((UILongPressGestureRecognizer *)fwd).allowableMovement;
        ((UILongPressGestureRecognizer *)fwd).numberOfTapsRequired = 4;
        const NSUInteger t = ((UILongPressGestureRecognizer *)fwd).numberOfTapsRequired;
        ((UILongPressGestureRecognizer *)fwd).minimumPressDuration = 2.1;
        const CFTimeInterval l = ((UILongPressGestureRecognizer *)fwd).minimumPressDuration;
        ((NSProgress *)fwd_progress).totalUnitCount = 0x123456789ALL;
        const int64_t u = ((NSProgress *)fwd_progress).totalUnitCount;
        ((UIButton *)fwd_button).contentEdgeInsets = UIEdgeInsetsMake(5, 6, 7, 8);
        const UIEdgeInsets e = ((UIButton *)fwd_button).contentEdgeInsets;
        DPReport(c, "fw.inv.forwarded.sent", YES, nil, FWJStrs(heard));
        DPReport(c, "fw.inv.forwarded.answered", YES, nil,
                 DPJStr([NSString stringWithFormat:@"%g %lu %.10g %lld %g %g %g %g", m, (unsigned long)t, l, u, e.top,
                                                   e.left, e.bottom, e.right]));
    });
}
