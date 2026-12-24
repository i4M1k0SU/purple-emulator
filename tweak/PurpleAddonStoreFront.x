// In the App Store app: a 32-bit app is shown and offered like any other.
//
// What a page shows is worked out by a script of Apple's that the app fetches,
// out of what the store's servers say. See store/script.h for what of it is in
// the way here. The list of what the account has bought comes from appstored,
// app by app, and is told the same.
#import <JavaScriptCore/JavaScriptCore.h>

#import "store/script.h"

@interface ASDPurchaseHistoryApp : NSObject
@end

%hookf(JSValueRef, JSEvaluateScript, JSContextRef context, JSStringRef script, JSObjectRef self,
       JSStringRef url, int line, JSValueRef *exception) {
    NSString *ours = StoreScript(CFBridgingRelease(JSStringCopyCFString(NULL, script)));
    if (!ours) return %orig;
    NSLog(@"PurpleAddon: the store's script shows 32-bit apps");
    JSStringRef changed = JSStringCreateWithCFString((__bridge CFStringRef)ours);
    JSValueRef value = %orig(context, changed, self, url, line, exception);
    JSStringRelease(changed);
    return value;
}

%hook ASDPurchaseHistoryApp

- (BOOL)is32BitOnly {
    return NO;
}

%end
