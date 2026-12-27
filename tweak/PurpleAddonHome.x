// In SpringBoard: the menu of a 32-bit app's icon has all of the app's own items, and
// the add-on's two besides.
//
// The home screen shows four of an app's items, those of its Info.plist before those it
// set as it ran. The add-on's two are in the Info.plist (standalone/HomeMenu.swift) and
// would take the place of two of the app's. Here they are left out of the count and put
// after the four.
//
// An app with none of the add-on's is not touched. On a system that has no such method
// nothing is hooked, and the four are the first of them all.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface SBSApplicationShortcutItem : NSObject
@property(copy, nonatomic) NSString *type;
@end

%hook SBHIconApplicationShortcutListComposer

+ (NSArray *)filteredApplicationShortcutItemsWithStaticApplicationShortcutItems:(NSArray *)shipped
                                                dynamicApplicationShortcutItems:(NSArray *)set {
    NSIndexSet *ours = [shipped indexesOfObjectsPassingTest:^BOOL(SBSApplicationShortcutItem *item, NSUInteger at, BOOL *stop) {
        return [item.type hasPrefix:@"jp.i4m1k0su.purple-addon."];
    }];
    if (!ours.count) return %orig;
    NSMutableArray *its = [shipped mutableCopy];
    [its removeObjectsAtIndexes:ours];
    NSArray *four = %orig(its, set);
    return [four ?: @[] arrayByAddingObjectsFromArray:[shipped objectsAtIndexes:ours]];
}

%end

%ctor {
    SEL four = @selector(filteredApplicationShortcutItemsWithStaticApplicationShortcutItems:dynamicApplicationShortcutItems:);
    if (class_getClassMethod(objc_getClass("SBHIconApplicationShortcutListComposer"), four)) {
        %init;
    }
}
