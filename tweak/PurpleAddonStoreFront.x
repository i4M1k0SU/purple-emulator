// In the App Store app: a 32-bit app is shown and offered like any other.
//
// What a page shows is worked out by a script of Apple's that the app fetches,
// out of what the store's servers say. See store/StoreScript.swift for what of it
// is in the way here. The list of what the account has bought comes from
// appstored, app by app, and is told the same.
#import <JavaScriptCore/JavaScriptCore.h>

#import "PurpleAddonStoreFront-Swift.h"

@interface ASDPurchaseHistoryApp : NSObject
@end

// The script is evaluated as text, or, once the app has it in a file, read by
// JavaScriptCore from there.
static void say(void) {
    NSLog(@"PurpleAddon: the store's script shows 32-bit apps");
}

%hook JSScript

+ (id)scriptOfType:(NSInteger)type
    memoryMappedFromASCIIFile:(NSURL *)file
                withSourceURL:(NSURL *)sourceURL
             andBytecodeCache:(NSURL *)cache
             inVirtualMachine:(JSVirtualMachine *)machine
                        error:(NSError **)error {
    id ours = file ? [PurpleStoreScript scriptOfType:type file:file sourceURL:sourceURL in:machine] : nil;
    if (!ours) return %orig;
    say();
    return ours;
}

%end

%hookf(JSValueRef, JSEvaluateScript, JSContextRef context, JSStringRef script, JSObjectRef self,
       JSStringRef url, int line, JSValueRef *exception) {
    NSString *ours = script ? [PurpleStoreScript changed:CFBridgingRelease(JSStringCopyCFString(NULL, script))] : nil;
    if (!ours) return %orig;
    say();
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
