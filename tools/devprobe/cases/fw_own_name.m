// The name an app's own class says it has where the app does not ask the runtime but the
// class: -description of the class, of an instance and of a collection that holds either.
// An app uses the first as a key, a nib's name or a cell's identifier.
#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface DPNamedThing : NSObject
@property (nonatomic, copy) NSString *said;
@end
@implementation DPNamedThing
@end
@interface DPNamedView : UIView
@end
@implementation DPNamedView
@end
@interface DPNamedPage : UIViewController
@end
@implementation DPNamedPage
@end
@interface DPNamedText : DPNamedThing
@end
@implementation DPNamedText
- (NSString *)description { return [NSString stringWithFormat:@"of %@ and %@", [self class], [super description]]; }
@end

// The text with each address said as the object's own or another.
static NSString *DPWithoutAddresses(NSString *text, id object) {
    if (!text) return @"nil";
    NSString *own = [NSString stringWithFormat:@"%p", object];
    NSString *out = object ? [text stringByReplacingOccurrencesOfString:own withString:@"0xOWN"] : text;
    NSRegularExpression *hex = [NSRegularExpression regularExpressionWithPattern:@"0x[0-9a-f]+" options:0 error:NULL];
    out = [hex stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:@"0xOTHER"];
    return [out stringByReplacingOccurrencesOfString:@"\n" withString:@"|"];
}

static void DPSayText(DPCase *c, NSString *name, NSString *text, id object) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:@[DPWithoutAddresses(text, object)] options:0 error:NULL];
    NSString *said = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    DPReport(c, name.UTF8String, YES, nil, [said substringWithRange:NSMakeRange(1, said.length - 2)]);
}

DP_CASE(fw_own_name, behaviour) {
    Class thing = [DPNamedThing class];
    DPSayText(c, @"class.description", [thing description], nil);
    DPSayText(c, @"class.debugDescription", [thing debugDescription], nil);
    DPSayText(c, @"class.format", [NSString stringWithFormat:@"%@", thing], nil);
    DPSayText(c, @"class.isEqual", [[thing description] isEqualToString:@"DPNamedThing"] ? @"yes" : @"no", nil);
    DPNamedThing *one = [[DPNamedThing alloc] init];
    DPSayText(c, @"instance.description", [one description], one);
    DPSayText(c, @"instance.debugDescription", [one debugDescription], one);
    DPSayText(c, @"instance.format", [NSString stringWithFormat:@"%@", one], one);
    DPSayText(c, @"instance.super", [[[DPNamedText alloc] init] description], nil);
    DPNamedView *view = [[DPNamedView alloc] initWithFrame:CGRectMake(0, 0, 10, 20)];
    DPSayText(c, @"view.description", [view description], view);
    DPNamedPage *page = [[DPNamedPage alloc] init];
    DPSayText(c, @"page.description", [page description], page);
    NSArray *classes = @[thing, [DPNamedView class], [NSString class]];
    DPSayText(c, @"array.description", [classes description], nil);
    DPSayText(c, @"array.format", [NSString stringWithFormat:@"%@", classes], nil);
    DPSayText(c, @"array.joined", [classes componentsJoinedByString:@","], nil);
    DPSayText(c, @"array.instances", [@[one] description], one);
    DPSayText(c, @"array.valueForKey", [[classes valueForKey:@"description"] description], nil);
    DPSayText(c, @"dictionary.description", [@{ @"it" : one, @"class" : thing } description], one);
    DPSayText(c, @"set.description", [[NSSet setWithObject:thing] description], nil);
    DPSayText(c, @"value.nonretained", [[NSValue valueWithNonretainedObject:one] description], one);
    DPSayText(c, @"cf.description", CFBridgingRelease(CFCopyDescription((__bridge CFTypeRef)one)), one);
    DPSayText(c, @"cf.array", CFBridgingRelease(CFCopyDescription((__bridge CFTypeRef)[classes objectAtIndex:0])), nil);
    DPSayText(c, @"string.class", [[@"a" class] description], nil);
    DPSayText(c, @"number.class", [[@1 class] description], nil);
    DPSayText(c, @"array.class", [[@[one] class] description], nil);
    DPSayText(c, @"defaults.class", [[[NSUserDefaults standardUserDefaults] class] description], nil);
    DPSayText(c, @"application.class", [[[UIApplication sharedApplication] class] description], nil);
    DPSayText(c, @"textview.class", [[UITextView class] description], nil);
    UITextView *text = [[UITextView alloc] initWithFrame:CGRectMake(0, 0, 10, 20)];
    DPSayText(c, @"textview.instance", [[text description] substringToIndex:12], text);
    [one addObserver:view forKeyPath:@"said" options:0 context:NULL];
    DPSayText(c, @"observed.description", [one description], one);
    DPSayText(c, @"observed.class", [[one class] description], nil);
    DPSayText(c, @"observed.format", [NSString stringWithFormat:@"%@", one], one);
    [one removeObserver:view forKeyPath:@"said"];
    @try {
        [(id)one performSelector:NSSelectorFromString(@"notOfAnyClass")];
    } @catch (NSException *e) {
        DPSayText(c, @"raised.reason", e.reason, one);
        DPSayText(c, @"raised.description", [e description], one);
    }
    @try {
        [one setValue:@"x" forKey:@"nothing"];
    } @catch (NSException *e) {
        DPSayText(c, @"undefinedKey.reason", e.reason, one);
        DPSayText(c, @"undefinedKey.object", [[e.userInfo allKeys] componentsJoinedByString:@","], one);
    }
    @try {
        [one removeObserver:view forKeyPath:@"said"];
    } @catch (NSException *e) {
        DPSayText(c, @"notObserved.reason", e.reason, one);
    }
}
