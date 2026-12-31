// As much of iOS's GLKit as core/src/metal_gl.mm names. See ../UIKit/UIKit.h.
#pragma once

#import <UIKit/UIKit.h>

@class GLKView;

@protocol GLKViewDelegate <NSObject>
- (void)glkView:(GLKView*)view drawInRect:(CGRect)rect;
@end

typedef NS_ENUM(int, GLKViewDrawableColorFormat) {
    GLKViewDrawableColorFormatRGBA8888 = 0,
    GLKViewDrawableColorFormatRGB565,
    GLKViewDrawableColorFormatSRGBA8888,
};

@interface GLKView : UIView
@property(nonatomic, assign) id<GLKViewDelegate> delegate;
@property(nonatomic) GLKViewDrawableColorFormat drawableColorFormat;
@property(nonatomic, retain) id context;
- (void)bindDrawable;
- (void)display;
@end
