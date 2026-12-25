#import "purchase.h"

#import <objc/runtime.h>

NSUInteger StoreTakeEveryItem(id task) {
    Ivar itemsVariable = class_getInstanceVariable(object_getClass(task), "_storeItems");
    const char *type = itemsVariable ? ivar_getTypeEncoding(itemsVariable) : NULL;
    if (!type || type[0] != '@') return 0;
    id items = object_getIvar(task, itemsVariable);
    if (![items isKindOfClass:NSArray.class]) return 0;
    NSUInteger taken = 0;
    for (id item in items) {
        Ivar only = class_getInstanceVariable(object_getClass(item), "_supports32BitOnly");
        if (!only || strcmp(ivar_getTypeEncoding(only), @encode(BOOL)) != 0) continue;
        BOOL *is = (BOOL *)((uint8_t *)(__bridge void *)item + ivar_getOffset(only));
        if (!*is) continue;
        *is = NO;
        taken++;
    }
    return taken;
}
