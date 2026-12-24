// In appstored: a 32-bit app is downloaded like any other.
//
// The App Store still has these apps for the account that bought them.
// appstored asks twice whether an app has no 64-bit code, and ends the matter
// if it has none, before anything is fetched: of what the purchase came back
// with (store/purchase.h), and of each download it has on record ("Application
// only supports 32-bit architecture"). Here such an app can be installed
// (PurpleAddonInstall.x), so the answer is no both times.
//
// Nothing else the store says of an app is touched: whose it is, what it
// costs, and whether it still hands it out are the store's to answer.
#import <Foundation/Foundation.h>

#import "store/purchase.h"

%hook PurchaseImportTask

- (void)main {
    const NSUInteger taken = StoreTakeEveryItem(self);
    if (taken) NSLog(@"PurpleAddon: %lu 32-bit apps of a purchase are to be downloaded", (unsigned long)taken);
    %orig;
}

%end

%hook SQLiteMemoryEntity

- (id)valueForProperty:(NSString *)property {
    return [property isEqual:@"supports_32bit_only"] ? @NO : %orig;
}

%end
