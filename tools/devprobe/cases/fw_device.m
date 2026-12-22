// What UIDevice, UIScreen and UIApplication say of the device and the app
// (behaviour): the system's name and version, the model and the idiom, the
// screen's scales, sizes and modes, the status bar and the app's state. An
// app of the era compared systemName with "iPhone OS", parsed systemVersion,
// sized itself by the screen's mode. A value of the owner's -- the device's
// name, identifierForVendor, the old uniqueIdentifier -- is said by its form
// alone (DPJMasked, DPJShape); the state the device is in -- the battery,
// which way up it is, the brightness -- is a device line of its own, said by
// its form where it is the owner's.
//
// A build for an older SDK (build.py --sdk) asks the same questions, and
// UIKit may answer it otherwise. Lines fw.device.<what>.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "fw_common.h"

DP_CASE(fw_device_facts, behaviour) {
    UIDevice *d = [UIDevice currentDevice];
    FWTry(c, "fw.device.UIDevice", ^{
        DPReport(c, "fw.device.UIDevice", YES, nil,
                 DPJObject(@"systemName", DPJStr(d.systemName), @"systemVersion", DPJStr(d.systemVersion),
                           @"model", DPJStr(d.model), @"localizedModel", DPJStr(d.localizedModel),
                           @"userInterfaceIdiom", DPJInt(d.userInterfaceIdiom),
                           @"multitaskingSupported", DPJBool(d.multitaskingSupported),
                           @"generatesDeviceOrientationNotifications", DPJBool(d.generatesDeviceOrientationNotifications),
                           @"batteryMonitoringEnabled", DPJBool(d.batteryMonitoringEnabled),
                           @"proximityMonitoringEnabled", DPJBool(d.proximityMonitoringEnabled),
                           @"class", FWJClass(d), nil));
    });
    FWTry(c, "fw.device.UIDevice.owners", ^{
        SEL unique = NSSelectorFromString(@"uniqueIdentifier");
        const BOOL responds = [d respondsToSelector:unique];
        NSString *uniqueValue = responds ? ((NSString * (*)(id, SEL)) objc_msgSend)(d, unique) : nil;
        DPReport(c, "fw.device.UIDevice.owners", YES, nil,
                 DPJObject(@"name", DPJMasked(d.name), @"identifierForVendor", DPJShape(d.identifierForVendor.UUIDString),
                           @"respondsToUniqueIdentifier", DPJBool(responds),
                           @"uniqueIdentifier", DPJShape([uniqueValue isKindOfClass:[NSString class]] ? uniqueValue : nil),
                           nil));
    });
    FWTry(c, "fw.device.UIDevice.proximity", ^{
        // Set and put back at once: whether this model has the sensor.
        const BOOL before = d.proximityMonitoringEnabled;
        d.proximityMonitoringEnabled = YES;
        const BOOL on = d.proximityMonitoringEnabled;
        d.proximityMonitoringEnabled = before;
        DPReport(c, "fw.device.UIDevice.proximity", YES, nil,
                 DPJObject(@"afterSettingYES", DPJBool(on), @"putBack", DPJBool(d.proximityMonitoringEnabled == before), nil));
    });
    FWTry(c, "fw.device.UIDevice.systemVersion.compare", ^{
        NSString *v = d.systemVersion;
        DPReport(c, "fw.device.UIDevice.systemVersion.compare", YES, nil,
                 DPJObject(@"components", DPJUInt([v componentsSeparatedByString:@"."].count), @"floatValue",
                           DPJDouble(v.floatValue), @"vs4.0", DPJInt([v compare:@"4.0" options:NSNumericSearch]),
                           @"vs10.0", DPJInt([v compare:@"10.0" options:NSNumericSearch]),
                           @"firstCharacter", DPJStr(v.length ? [v substringToIndex:1] : nil), nil));
    });

    UIScreen *s = [UIScreen mainScreen];
    FWTry(c, "fw.device.UIScreen", ^{
        NSMutableArray *modes = [NSMutableArray array];
        for (UIScreenMode *m in s.availableModes) [modes addObject:FWJSize(m.size)];
        DPReport(c, "fw.device.UIScreen", YES, nil,
                 DPJObject(@"bounds", DPJRect(s.bounds), @"applicationFrame", DPJRect(s.applicationFrame),
                           @"scale", DPJDouble(s.scale), @"nativeScale", DPJDouble(s.nativeScale),
                           @"nativeBounds", DPJRect(s.nativeBounds), @"currentMode.size", FWJSize(s.currentMode.size),
                           @"currentMode.pixelAspectRatio", DPJDouble(s.currentMode.pixelAspectRatio),
                           @"preferredMode.size", FWJSize(s.preferredMode.size), @"availableModes", DPJArray(modes),
                           @"screens", DPJUInt([UIScreen screens].count), @"mirroredScreen", DPJBool(s.mirroredScreen != nil),
                           @"fixedCoordinateSpace.bounds", DPJRect(s.fixedCoordinateSpace.bounds),
                           @"coordinateSpace.bounds", DPJRect(s.coordinateSpace.bounds),
                           @"wantsSoftwareDimming", DPJBool(s.wantsSoftwareDimming),
                           @"overscanCompensation", DPJInt(s.overscanCompensation), nil));
    });

    UIApplication *a = [UIApplication sharedApplication];
    FWTry(c, "fw.device.UIApplication", ^{
        DPReport(c, "fw.device.UIApplication", YES, nil,
                 DPJObject(@"statusBarFrame", DPJRect(a.statusBarFrame), @"statusBarOrientation", DPJInt(a.statusBarOrientation),
                           @"statusBarHidden", DPJBool(a.statusBarHidden), @"statusBarStyle", DPJInt(a.statusBarStyle),
                           @"applicationState", DPJInt(a.applicationState),
                           @"applicationIconBadgeNumber", DPJInt(a.applicationIconBadgeNumber),
                           @"idleTimerDisabled", DPJBool(a.idleTimerDisabled),
                           @"networkActivityIndicatorVisible", DPJBool(a.networkActivityIndicatorVisible),
                           @"userInterfaceLayoutDirection", DPJInt(a.userInterfaceLayoutDirection),
                           @"protectedDataAvailable", DPJBool(a.protectedDataAvailable),
                           @"backgroundTimeRemaining.isMax", DPJBool(a.backgroundTimeRemaining > 1e300),
                           @"keyWindow.frame", DPJRect(a.keyWindow.frame), @"windows", DPJUInt(a.windows.count),
                           @"supportedOrientationsForKeyWindow",
                           DPJUInt([a supportedInterfaceOrientationsForWindow:a.keyWindow]),
                           @"class", FWJClass(a), @"delegateClass", FWJClass(a.delegate), nil));
    });
    FWTry(c, "fw.device.UIApplication.canOpenURL", ^{
        DPReport(c, "fw.device.UIApplication.canOpenURL", YES, nil,
                 DPJObject(@"ownScheme", DPJBool([a canOpenURL:[NSURL URLWithString:@"devprobe://"]]),
                           @"noSuchScheme", DPJBool([a canOpenURL:[NSURL URLWithString:@"devprobe-no-such-scheme://"]]),
                           nil));
    });
}

// The state the device is in when the cases run: not the system's choice,
// said so that a difference in a behaviour line can be read against it.
DP_CASE(fw_device_state, device) {
    UIDevice *d = [UIDevice currentDevice];
    FWTry(c, "fw.device.state", ^{
        const float brightness = (float)[UIScreen mainScreen].brightness;
        DPReport(c, "fw.device.state", YES, nil,
                 DPJObject(@"orientation", DPJInt(d.orientation), @"batteryLevelUnmonitored", DPJDouble(d.batteryLevel),
                           @"batteryStateUnmonitored", DPJInt(d.batteryState),
                           @"brightness", DPJStr(brightness >= 0 && brightness <= 1 ? @"between 0 and 1" : @"outside 0 and 1"),
                           nil));
    });
}
