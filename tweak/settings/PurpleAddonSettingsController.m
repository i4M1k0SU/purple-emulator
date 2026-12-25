// The add-on's page in the Settings app, which PreferenceLoader puts there.
//
// The page is Root.plist: the launcher's settings, with its words
// (Localizable.xcstrings) and its keys. They are kept in the add-on's own
// domain, which every standalone app reads and none writes (docs/standalone.md),
// and an app takes them up as it starts.
#import <CoreHaptics/CoreHaptics.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

static NSString *const kDomain = @"jp.i4m1k0su.purple-addon";

@interface PurpleAddonSettingsController : PSListController
@end

@implementation PurpleAddonSettingsController

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    NSMutableArray<PSSpecifier *> *all = [self loadSpecifiersFromPlistName:@"Root" target:self];
    // What this device has no use for: the other kind of screen's switch, and
    // the choice between two motors where there is one or none.
    const BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    NSMutableSet *without =
        [NSMutableSet setWithArray:pad ? @[ @"phone", @"phoneSwitch" ] : @[ @"pad", @"padSwitch" ]];
    if (!CHHapticEngine.capabilitiesForHardware.supportsHaptics)
        [without addObjectsFromArray:@[ @"haptics", @"hapticsChoice" ]];
    [all filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(PSSpecifier *one, id bindings) {
             return ![without containsObject:one.identifier ?: @""];
         }]];
    _specifiers = all;
    return _specifiers;
}

// The slider's value is a number with a fraction, and the setting is whole
// steps of the launcher's.
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    if ([[specifier propertyForKey:@"key"] isEqual:@"setting.audio"])
        value = @(lround([value doubleValue] / 10) * 10);
    [super setPreferenceValue:value specifier:specifier];
}

- (void)reset {
    CFStringRef domain = (__bridge CFStringRef)kDomain;
    NSArray *keys = CFBridgingRelease(
        CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    if (keys)
        CFPreferencesSetMultiple(NULL, (__bridge CFArrayRef)keys, domain, kCFPreferencesCurrentUser,
                                 kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize(domain);
    [self reloadSpecifiers];
}

@end
