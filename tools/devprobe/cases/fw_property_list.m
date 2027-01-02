// What a class of the system's tells an app that lists its properties, and whether each can be read by its name.
//
//   fw.proplist.<Class>       the names class_copyPropertyList gives for it, in its order
//   fw.proplist.read          of those of NSObject, the ones an object of the app's own class refuses by
//                             -valueForKey:
//   fw.proplist.again         those of a class that declares two again which the classes above it have, and the type
//                             of each by its name
//   fw.proplist.all           whether -dictionaryWithValuesForKeys: takes all there are from the app's class
//                             up to NSObject
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "fw_common.h"
#import "runner.h"

@interface DPModelOfItsOwn : NSObject
@property(nonatomic, copy) NSString *word;
@property(nonatomic, assign) int number;
@end
@implementation DPModelOfItsOwn
@synthesize word, number;
@end
@interface DPModelBelow : DPModelOfItsOwn {
    short number2;
    NSString *ofItsOwn;
}
@property(nonatomic, assign) short number;
@property(nonatomic, copy) NSString *description;
@end
@implementation DPModelBelow
@synthesize number = number2, description = ofItsOwn;
@end

static NSArray *listOf(Class c) {
    unsigned n = 0;
    objc_property_t *const all = class_copyPropertyList(c, &n);
    NSMutableArray *const names = [NSMutableArray array];
    for (unsigned i = 0; i < n; ++i) [names addObject:@(property_getName(all[i]))];
    free(all);
    return names;
}
DP_CASE(fw_proplist_nsobject, device) {
    NSArray *const names = listOf([NSObject class]);
    DPReport(c, "fw.proplist.NSObject", YES, nil, DPJObject(@"n", DPJInt((long)names.count), @"names", DPJStr([names componentsJoinedByString:@" "]), nil));
    DPModelOfItsOwn *const one = [[DPModelOfItsOwn alloc] init];
    NSMutableArray *const refused = [NSMutableArray array], *const read = [NSMutableArray array];
    for (NSString *name in names) {
        @try { [read addObject:[one valueForKey:name] ?: [NSNull null]]; } @catch (NSException *e) { [refused addObject:name]; }
    }
    DPReport(c, "fw.proplist.read", YES, nil, DPJStr([refused componentsJoinedByString:@" "]));
    NSMutableArray *const all = [NSMutableArray array];
    for (Class k = [DPModelOfItsOwn class]; k; k = class_getSuperclass(k)) [all addObjectsFromArray:listOf(k)];
    NSString *said = nil;
    @try { said = [NSString stringWithFormat:@"%d", (int)[one dictionaryWithValuesForKeys:all].count]; }
    @catch (NSException *e) { said = e.reason; }
    DPReport(c, "fw.proplist.all", YES, nil, DPJStr(said));
}
DP_CASE(fw_proplist_again, device) {
    NSMutableArray *const types = [NSMutableArray array];
    for (Class k in @[[DPModelOfItsOwn class], [DPModelBelow class]])
        for (NSString *name in @[@"number", @"description"])
            [types addObject:@(property_getAttributes(class_getProperty(k, name.UTF8String)))];
    DPReport(c, "fw.proplist.again", YES, nil,
             DPJObject(@"names", DPJStr([listOf([DPModelBelow class]) componentsJoinedByString:@" "]), @"types",
                       DPJStr([types componentsJoinedByString:@" "]), nil));
}
DP_CASE(fw_proplist_others, device) {
    for (NSString *of in @[@"UIResponder", @"UIView", @"UIViewController", @"UILabel", @"UIButton", @"UIBarButtonItem", @"NSString", @"NSArray", @"CALayer"]) {
        NSArray *const names = listOf(NSClassFromString(of));
        DPReport(c, [@"fw.proplist." stringByAppendingString:of].UTF8String, YES, nil,
                 DPJObject(@"n", DPJInt((long)names.count), @"names", DPJStr([names componentsJoinedByString:@" "]), nil));
    }
}
