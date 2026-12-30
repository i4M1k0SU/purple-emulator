// The colour a nib of the time names rather than spells (device). Interface
// Builder of iPhone OS 2 to 4 wrote a pattern of the system's into a nib as the
// name of the method that makes it, under UIPatternSelector: the ground of a
// grouped table, the back of a page that flips over, the ground beneath a
// scroll view's page.
//   fw.nib.colour.*   what UIColor reads of a coder that holds such a name:
//                     whether it is the colour that method makes, and its parts
// The coder is one of the case's own and answers from a dictionary.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "fw_common.h"

@interface FWNamedCoder : NSCoder
@property (nonatomic, copy) NSDictionary *values;
@end
@implementation FWNamedCoder
- (BOOL)allowsKeyedCoding { return YES; }
- (BOOL)requiresSecureCoding { return NO; }
- (BOOL)containsValueForKey:(NSString *)k { return self.values[k] != nil; }
- (id)decodeObjectForKey:(NSString *)k { return self.values[k]; }
- (id)decodeObjectOfClass:(Class)c forKey:(NSString *)k { return self.values[k]; }
- (id)decodeObjectOfClasses:(NSSet *)c forKey:(NSString *)k { return self.values[k]; }
- (float)decodeFloatForKey:(NSString *)k { return [self.values[k] floatValue]; }
- (double)decodeDoubleForKey:(NSString *)k { return [self.values[k] doubleValue]; }
- (NSInteger)decodeIntegerForKey:(NSString *)k { return [self.values[k] integerValue]; }
- (int)decodeIntForKey:(NSString *)k { return [self.values[k] intValue]; }
- (BOOL)decodeBoolForKey:(NSString *)k { return [self.values[k] boolValue]; }
- (const uint8_t *)decodeBytesForKey:(NSString *)k returnedLength:(NSUInteger *)length {
    if (length) *length = 0;
    return NULL;
}
@end

static NSString *colourParts(UIColor *c) {
    if (!c) return @"none";
    if (CGColorSpaceGetModel(CGColorGetColorSpace(c.CGColor)) == kCGColorSpaceModelPattern) return @"a pattern";
    CGFloat r = -1, g = -1, b = -1, a = -1;
    [c getRed:&r green:&g blue:&b alpha:&a];
    return [NSString stringWithFormat:@"%.2f %.2f %.2f %.2f", r, g, b, a];
}

DP_CASE(fw_nib_colour, device) {
    for (NSString *name in @[ @"groupTableViewBackgroundColor", @"viewFlipsideBackgroundColor",
                              @"scrollViewTexturedBackgroundColor", @"underPageBackgroundColor" ]) {
        FWNamedCoder *coder = [FWNamedCoder new];
        coder.values = @{@"UIPatternSelector" : name};
        SEL make = NSSelectorFromString(name);
        UIColor *made = [UIColor respondsToSelector:make]
                            ? ((UIColor * (*)(id, SEL)) objc_msgSend)([UIColor class], make) : nil;
        UIColor *read = [[UIColor alloc] initWithCoder:coder];
        DPReport(c, [@"fw.nib.colour." stringByAppendingString:name].UTF8String, YES, nil,
                 DPJObject(@"itsName", DPJBool([read isEqual:made]), @"read", DPJStr(colourParts(read)), nil));
    }
}
