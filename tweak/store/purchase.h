// What a purchase came back with, of an app with no 64-bit code.
//
// The store's servers sell and hand out such an app as they do any other.
// appstored makes a StoreItem of each app in the answer, with whether it has no
// 64-bit code, and its PurchaseImportTask drops one that has none before there
// is a download: "Unsupported 32-Bit application", and to the person that the
// app's developer has to update it.
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Has the items of `task`, a PurchaseImportTask that has not run yet, say that
// they have 64-bit code, and returns how many did not. Both are read by the
// names of their instance variables, and what does not have them, or has
// something else by the name, is left as it is.
NSUInteger StoreTakeEveryItem(id task);

NS_ASSUME_NONNULL_END
