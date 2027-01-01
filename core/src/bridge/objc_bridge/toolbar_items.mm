// Part of core/src/bridge/objc_bridge.mm: where a toolbar's items stand in it, and what this side
// knows of one at the foot of a page and of the views in one. See docs/uikit.md, "The toolbar at the foot
// of a page" and "A view given to a bar".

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

// On a toolbar: the items the app gave it, and whether this side lays them out. See bar_views.mm.
@interface Ios32RowOfABar : NSObject {
@public
    NSArray* given;
    bool laid_here;
}
@end
@implementation Ios32RowOfABar
- (void)dealloc {
    [given release];
    [super dealloc];
}
@end

// What stands for an item of the system's drawing in a row this side lays out. The item has it.
@interface Ios32ItemsButton : UIButton {
@public
    UIBarButtonItem* item;  // not held
}
@end
@implementation Ios32ItemsButton
- (void)pressed:(id)sender event:(UIEvent*)event {
    if (item.action) [UIApplication.sharedApplication sendAction:item.action to:item.target from:item forEvent:event];
}
- (void)tintColorDidChange {
    [super tintColorDidChange];
    [self setTitleColor:self.tintColor forState:UIControlStateNormal];
}
- (void)setHighlighted:(BOOL)pressed {
    [super setHighlighted:pressed];
    self.alpha = pressed ? 0.3 : 1;
}
// As much as the phone's took, 44 points either way.
- (BOOL)pointInside:(CGPoint)at withEvent:(UIEvent*)event {
    const CGSize has = self.bounds.size;
    return CGRectContainsPoint(CGRectInset(self.bounds, MIN(0, (has.width - 44) / 2), MIN(0, (has.height - 44) / 2)), at);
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

// Which of the system's an item is, or nil. An item does not say it but to an archive, and by what name
// it says it is read off the two spaces; -1 where nobody can tell.
static NSNumber* whichOfTheSystems(UIBarButtonItem* item) {
    static NSString* const named = []() -> NSString* {
        NSDictionary* const grows = whatAnItemSays(aSpace(UIBarButtonSystemItemFlexibleSpace));
        NSDictionary* const fixed = whatAnItemSays(aSpace(UIBarButtonSystemItemFixedSpace));
        for (NSString* key in grows)
            if ([grows[key] integerValue] == UIBarButtonSystemItemFlexibleSpace &&
                [fixed[key] integerValue] == UIBarButtonSystemItemFixedSpace)
                return [key copy];
        return nil;
    }();
    return named ? whatAnItemSays(item)[named] : @(-1);
}

// Whether an item is a space that takes what room there is. Where nobody can tell, the items stay where
// UIKit has them.
static bool isASpaceThatGrows(UIBarButtonItem* item) {
    NSNumber* const which = whichOfTheSystems(item);
    return which && (which.integerValue == UIBarButtonSystemItemFlexibleSpace || which.integerValue < 0);
}

static bool isASpace(UIBarButtonItem* item) {
    NSNumber* const which = whichOfTheSystems(item);
    return which && (which.integerValue == UIBarButtonSystemItemFlexibleSpace || which.integerValue == UIBarButtonSystemItemFixedSpace);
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
