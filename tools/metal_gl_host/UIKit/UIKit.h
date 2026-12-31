// As much of UIKit as core/src/metal_gl.mm names, for the Mac build of it that
// tools/metal_gl_check.mm runs. The check draws into textures and has no view,
// so none of these is ever sent anything. See metal_gl_host/prefix.h.
#pragma once

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

typedef NS_ENUM(NSInteger, UIInterfaceOrientation) {
    UIInterfaceOrientationUnknown = 0,
    UIInterfaceOrientationPortrait = 1,
    UIInterfaceOrientationPortraitUpsideDown = 2,
    UIInterfaceOrientationLandscapeRight = 3,
    UIInterfaceOrientationLandscapeLeft = 4,
};

@class UIWindow;

@interface UIView : NSObject
@property(nonatomic) CGRect frame;
@property(nonatomic) CGRect bounds;
@property(nonatomic) CGPoint center;
@property(nonatomic) CGAffineTransform transform;
@property(nonatomic) CGFloat contentScaleFactor;
@property(nonatomic, getter=isHidden) BOOL hidden;
@property(nonatomic, readonly) CALayer* layer;
@property(nonatomic, readonly) UIView* superview;
@property(nonatomic, readonly) UIWindow* window;
- (void)drawRect:(CGRect)rect;
@end

@interface UIWindow : UIView
@property(nonatomic) CGFloat windowLevel;
@property(nonatomic, assign) id screen;
@end

typedef NS_ENUM(NSInteger, UIImageOrientation) { UIImageOrientationUp = 0 };

@interface UIImage : NSObject
+ (UIImage*)imageWithCGImage:(CGImageRef)image scale:(CGFloat)scale orientation:(UIImageOrientation)orientation;
@end

@interface NSValue (Ios32MetalGlHost)
@property(nonatomic, readonly) CGSize CGSizeValue;
+ (NSValue*)valueWithCGSize:(CGSize)size;
@end

static inline NSString* NSStringFromCGRect(CGRect r) { return NSStringFromRect(r); }
