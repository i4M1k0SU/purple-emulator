// Part of core/src/bridge/objc_bridge.mm: where a toolbar's items stand in it, and what this side
// knows of one at the foot of a page. See docs/uikit.md, "The toolbar at the foot of a page".

#if TARGET_OS_IPHONE
// What of a toolbar at the foot this side has settled, on the navigation controller.
@interface Ios32FootOfAPage : NSObject {
@public
    const void* page;  // whose items the bar was given; not held and never messaged
    NSArray* items;
    bool was_shown;
    bool through;
}
@end
@implementation Ios32FootOfAPage
- (void)dealloc {
    [items release];
    [super dealloc];
}
@end

// On an item: that it is this side's.
static char kIos32EndsTheItems;

// What an item of the guest's or a nib's says of itself to an archive.
@interface Ios32WhatAnItemSays : NSCoder {
@public
    NSMutableDictionary* said;
}
@end
@implementation Ios32WhatAnItemSays
- (instancetype)init {
    if ((self = [super init])) said = [NSMutableDictionary new];
    return self;
}
- (void)dealloc {
    [said release];
    [super dealloc];
}
- (BOOL)allowsKeyedCoding { return YES; }
- (void)encodeInteger:(NSInteger)value forKey:(NSString*)key { said[key] = @(value); }
- (void)encodeInt:(int)value forKey:(NSString*)key { said[key] = @(value); }
- (void)encodeInt32:(int32_t)value forKey:(NSString*)key { said[key] = @(value); }
- (void)encodeInt64:(int64_t)value forKey:(NSString*)key { said[key] = @(value); }
- (void)encodeObject:(id)value forKey:(NSString*)key {}
- (void)encodeConditionalObject:(id)value forKey:(NSString*)key {}
- (void)encodeBool:(BOOL)value forKey:(NSString*)key {}
- (void)encodeFloat:(float)value forKey:(NSString*)key {}
- (void)encodeDouble:(double)value forKey:(NSString*)key {}
- (void)encodeBytes:(const uint8_t*)value length:(NSUInteger)length forKey:(NSString*)key {}
@end

static NSDictionary* whatAnItemSays(UIBarButtonItem* item) {
    Ios32WhatAnItemSays* const to = [[Ios32WhatAnItemSays new] autorelease];
    SEL const says = @selector(encodeWithCoder:);
    // UIKit's own, whatever a class of the app's would add.
    ((void (*)(id, SEL, NSCoder*))class_getMethodImplementation(UIBarButtonItem.class, says))(item, says, to);
    return to->said;
}

static UIBarButtonItem* aSpace(UIBarButtonSystemItem which) {
    return [[[UIBarButtonItem alloc] initWithBarButtonSystemItem:which target:nil action:nil] autorelease];
}

// Whether an item is a space that takes what room there is. An item does not say which of the system's
// it is but to an archive, and by what name it says it is read off the two spaces.
static bool isASpaceThatGrows(UIBarButtonItem* item) {
    static NSString* const named = []() -> NSString* {
        NSDictionary* const grows = whatAnItemSays(aSpace(UIBarButtonSystemItemFlexibleSpace));
        NSDictionary* const fixed = whatAnItemSays(aSpace(UIBarButtonSystemItemFixedSpace));
        for (NSString* key in grows)
            if ([grows[key] integerValue] == UIBarButtonSystemItemFlexibleSpace &&
                [fixed[key] integerValue] == UIBarButtonSystemItemFixedSpace)
                return [key copy];
        return nil;
    }();
    if (!named) return true;  // nobody can tell: the items stay where UIKit has them
    NSNumber* const which = whatAnItemSays(item)[named];
    return which && which.integerValue == UIBarButtonSystemItemFlexibleSpace;
}

// Items with no space among them that grows stood from the left end of a toolbar. Since iOS 26 they
// stand in the middle, so UIKit is given such a space after the last; the app is not told of it.
static NSArray* itemsFromTheLeft(NSArray* items) {
    if (!items.count) return items;
    for (UIBarButtonItem* item in items)
        if (![item isKindOfClass:UIBarButtonItem.class] || isASpaceThatGrows(item)) return items;
    UIBarButtonItem* const end = aSpace(UIBarButtonSystemItemFlexibleSpace);
    objc_setAssociatedObject(end, &kIos32EndsTheItems, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return [items arrayByAddingObject:end];
}

static NSArray* itemsTheAppGave(NSArray* items) {
    if (!objc_getAssociatedObject(items.lastObject, &kIos32EndsTheItems)) return items;
    return [items subarrayWithRange:NSMakeRange(0, items.count - 1)];
}
#endif
