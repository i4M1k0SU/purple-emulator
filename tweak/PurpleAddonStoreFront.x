// In the App Store app: a 32-bit app is shown and offered like any other, and is
// told from the others by its name and the colour of its button.
//
// What a page shows is worked out by a script of Apple's that the app fetches,
// out of what the store's servers say. See store/StoreScript.swift for what of it
// is in the way here, and store/StoreLabel.swift for how one is told from the
// others. The list of what the account has bought comes from appstored, app by
// app, and is told the same.
#import <JavaScriptCore/JavaScriptCore.h>
#import <UIKit/UIKit.h>

#import "PurpleAddonStoreFront-Swift.h"

@interface ASDPurchaseHistoryApp : NSObject
- (BOOL)is32BitOnly;
- (int64_t)storeItemID;
@end

// The button to get or open an app. The page of one app is a program of its own, with
// a class of its own for it.
@interface OfferButton : UIControl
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

// How a script that was read from a file is evaluated.
%hook JSContext

- (JSValue *)evaluateJSScript:(id)script {
    [PurpleStoreLabel labelAppsIn:self];
    return %orig;
}

%end

%hookf(JSValueRef, JSEvaluateScript, JSContextRef context, JSStringRef script, JSObjectRef self,
       JSStringRef url, int line, JSValueRef *exception) {
    NSString *ours = script ? [PurpleStoreScript changed:CFBridgingRelease(JSStringCopyCFString(NULL, script))] : nil;
    if (!ours) return %orig;
    say();
    [PurpleStoreLabel labelAppsIn:[JSContext contextWithJSGlobalContextRef:JSContextGetGlobalContext(context)]];
    JSStringRef changed = JSStringCreateWithCFString((__bridge CFStringRef)ours);
    JSValueRef value = %orig(context, changed, self, url, line, exception);
    JSStringRelease(changed);
    return value;
}

// Whether it is us who asks what appstored said.
static _Thread_local BOOL isForUs;

static NSString *shown(ASDPurchaseHistoryApp *app, NSString *name) {
    isForUs = YES;
    const BOOL is32BitOnly = app.is32BitOnly;
    isForUs = NO;
    return is32BitOnly ? [PurpleStoreLabel name:name ofApp:app.storeItemID] : name;
}

%hook ASDPurchaseHistoryApp

- (BOOL)is32BitOnly {
    if (!isForUs) return NO;
    return %orig;
}

- (NSString *)title {
    return shown(self, %orig);
}

- (NSString *)longTitle {
    return shown(self, %orig);
}

%end

// What appstored is told to get goes by its own name, as on the home screen while it
// comes.
%hook ASDPurchase

- (void)setItemName:(NSString *)name {
    %orig([PurpleStoreLabel nameWithoutLabel:name]);
}

%end

%hook OfferButton

- (void)layoutSubviews {
    %orig;
    [PurpleStoreLabel colour:self];
}

// It is shown again each time it is given an app, and is not always laid out for that.
- (void)setHidden:(BOOL)hidden {
    %orig;
    [self setNeedsLayout];
}

%end

%ctor {
    %init(OfferButton = objc_getClass("_TtC8AppStore11OfferButton")
              ?: objc_getClass("_TtC20ProductPageExtension11OfferButton"));
}
