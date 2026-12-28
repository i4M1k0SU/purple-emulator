// As much of iOS's GLKit as core/src/metal_gl.mm names. See ../UIKit/UIKit.h.
#pragma once

#import <UIKit/UIKit.h>

@class GLKView;

@protocol GLKViewDelegate <NSObject>
- (void)glkView:(GLKView*)view drawInRect:(CGRect)rect;
@end

@interface GLKView : UIView
@property(nonatomic, assign) id<GLKViewDelegate> delegate;
@property(nonatomic, retain) id context;
- (void)bindDrawable;
- (void)display;
@end
