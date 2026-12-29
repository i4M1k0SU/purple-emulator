// Part of core/src/bridge/objc_bridge.mm: what is behind a table's cell, for a guest whose SDK is older than the answer today's UIKit gives.
// Inside namespace ios32, as every part of the file is.

#if TARGET_OS_IPHONE
// What an iPhone 5 on iOS 9 shows behind a cell, by the SDK the program was
// linked with (fw.cellback.* in tools/devprobe; docs/uikit.md):
//
//   - before iOS 7, a plain table's cell has the table's background colour,
//     whatever the program gave the cell before it answered it, and again
//     when the table is given another colour. Only a colour set as the row is
//     about to be shown, or later, is the cell's own.
//   - before iOS 7, a grouped table's cell with a background view of the
//     program's shows nothing of its own colour round or through the view:
//     the colour was the group's rounded picture's, which the view replaces.
//     A bundle that names no SDK is of iPhone OS 2 and older than all of them.
//   - for every SDK a colour of nil is no colour. Today's UIKit takes it for
//     "the default", which is white.
//
// Today's gives every cell nobody coloured the default. So a program that put
// a picture behind a clear table, drew in white and left the cells alone had
// white writing on white rows.
//
// The methods called are UIKit's own, not a guest class's below them: a guest
// that overrides a setter is asked nothing it was not asked by the device.
static const char kOwnGround = 0;  // a cell's own colour, or NSNull, while it shows none

static bool cellsAreGroundedAsBeforeIOS7(double linked_sdk) { return linked_sdk < 7.0; }

static void setGroundOf(UIView* cell, UIColor* colour) {
    static const IMP own = class_getMethodImplementation(UITableViewCell.class, @selector(setBackgroundColor:));
    ((void (*)(id, SEL, id))own)(cell, @selector(setBackgroundColor:), colour);
}

static UIColor* groundOf(UIView* view, Class cls) {
    return ((id (*)(id, SEL))class_getMethodImplementation(cls, @selector(backgroundColor)))(
        view, @selector(backgroundColor));
}

static UITableView* tableAround(UIView* cell) {
    UIView* up = cell.superview;
    while (up && ![up isKindOfClass:UITableView.class]) up = up.superview;
    return (UITableView*)up;
}

// A cell in its table, or about to be: given the ground the device's had.
static void groundACell(UITableViewCell* cell, UITableView* table) {
    if (table.style == UITableViewStylePlain) {
        setGroundOf(cell, groundOf(table, UITableView.class) ?: UIColor.clearColor);
        return;
    }
    id kept = objc_getAssociatedObject(cell, &kOwnGround);
    if (cell.backgroundView) {
        if (!kept)
            objc_setAssociatedObject(cell, &kOwnGround, groundOf(cell, UITableViewCell.class) ?: (id)NSNull.null,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        setGroundOf(cell, UIColor.clearColor);
    } else if (kept) {
        setGroundOf(cell, kept == NSNull.null ? nil : kept);
        objc_setAssociatedObject(cell, &kOwnGround, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

// The guest's data source answered `cell` for a row of `table`.
void aTableIsGivenACell(void* cell, void* table, double linked_sdk) {
    if (!cellsAreGroundedAsBeforeIOS7(linked_sdk) || !NSThread.isMainThread) return;
    if (![(id)cell isKindOfClass:UITableViewCell.class] || ![(id)table isKindOfClass:UITableView.class]) return;
    groundACell((UITableViewCell*)cell, (UITableView*)table);
}

// -setBackgroundColor: or -setBackgroundView:, sent by the guest to a table or
// a cell and about to reach UIKit's own method. Whether it was answered here.
bool aGroundIsSet(void* to, const char* selector, void* value, double linked_sdk) {
    if (!NSThread.isMainThread) return false;
    const bool before7 = cellsAreGroundedAsBeforeIOS7(linked_sdk);
    const bool colour = strcmp(selector, "setBackgroundColor:") == 0;
    if ([(id)to isKindOfClass:UITableViewCell.class]) {
        auto cell = (UITableViewCell*)to;
        if (colour) {
            UIColor* const given = (id)value ?: UIColor.clearColor;
            const bool hidden = objc_getAssociatedObject(cell, &kOwnGround) != nil;
            if (hidden)
                objc_setAssociatedObject(cell, &kOwnGround, given, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            else
                setGroundOf(cell, given);
            return true;
        }
        UITableView* const table = tableAround(cell);
        if (!table) return false;
        // The default a cell of nobody's colour has is seen through a view
        // of the program's, from iOS 7 on; today's UIKit gives it only to a
        // cell that is in no table yet.
        UIColor* const its = [groundOf(cell, UITableViewCell.class) ?: UIColor.whiteColor retain];
        static const IMP own = class_getMethodImplementation(UITableViewCell.class, @selector(setBackgroundView:));
        ((void (*)(id, SEL, id))own)(cell, @selector(setBackgroundView:), (id)value);
        setGroundOf(cell, its);
        [its release];
        if (before7 && table.style != UITableViewStylePlain) groundACell(cell, table);
        return true;
    }
    if (!before7 || !colour || ![(id)to isKindOfClass:UITableView.class]) return false;
    auto table = (UITableView*)to;
    static const IMP own = class_getMethodImplementation(UITableView.class, @selector(setBackgroundColor:));
    ((void (*)(id, SEL, id))own)(table, @selector(setBackgroundColor:), (id)value);
    // Its views, and not -visibleCells, which has a table that nobody has
    // laid out yet ask for its rows.
    if (table.style == UITableViewStylePlain)
        for (UIView* view in table.subviews)
            if ([view isKindOfClass:UITableViewCell.class]) groundACell((UITableViewCell*)view, table);
    return true;
}
#endif
