// In appstored: a 32-bit app is downloaded like any other.
//
// The App Store still has these apps for the account that bought them.
// appstored keeps with each download whether the app has no 64-bit code, and
// ends one that has none ("Application only supports 32-bit architecture")
// before anything is fetched. Here such an app can be installed
// (PurpleAddonInstall.x), so the answer is no. What is on record stays what the
// store said: with the add-on gone, the device does as it did.
//
// Nothing else the store says of an app is touched: whose it is, what it
// costs, and whether it still hands it out are the store's to answer.
#import <Foundation/Foundation.h>

%hook SQLiteMemoryEntity

- (id)valueForProperty:(NSString *)property {
    return [property isEqual:@"supports_32bit_only"] ? @NO : %orig;
}

%end
