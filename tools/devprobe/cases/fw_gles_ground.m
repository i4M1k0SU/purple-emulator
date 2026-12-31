// What is seen through a CAEAGLLayer whose picture's alpha is 0, for each colour
// format the app can ask for and with the view told that it is opaque, that it is
// not, and told nothing: the colour on the screen over a white window, and what
// OpenGL says of the alpha; and the same through a GLKView. Lines
// fw.gles.ground.<format>.<opaque>.

#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES1/gl.h>
#import <OpenGLES/ES1/glext.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>

#import "fw_common.h"

@interface DPGroundView : UIView
@end
@interface NSObject (DPGroundKit)
- (id)initWithFrame:(CGRect)frame context:(EAGLContext *)context;
- (void)setDrawableColorFormat:(int)format;
- (void)display;
@end
@interface DPGroundPainter : NSObject
@end
@implementation DPGroundPainter
- (void)glkView:(id)view drawInRect:(CGRect)rect {
    glClearColor(0, 0.5f, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
}
@end
@implementation DPGroundView
+ (Class)layerClass {
    return [CAEAGLLayer class];
}
@end

static NSString *seenAt(UIWindow *w, CGPoint at) {
    unsigned char px[4] = {0};
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef to = CGBitmapContextCreate(px, 1, 1, 8, 4, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextTranslateCTM(to, -at.x, at.y - w.bounds.size.height);
    UIGraphicsPushContext(to);
    CGContextTranslateCTM(to, 0, w.bounds.size.height);
    CGContextScaleCTM(to, 1, -1);
    [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:YES];
    UIGraphicsPopContext();
    CGContextRelease(to);
    CGColorSpaceRelease(rgb);
    return [NSString stringWithFormat:@"%d %d %d", px[0], px[1], px[2]];
}

DP_CASE(fw_gles_ground, behaviour) {
    UIWindow *const own = [UIApplication sharedApplication].keyWindow;
    UIView *const below = [[UIView alloc] initWithFrame:own.bounds];
    below.backgroundColor = [UIColor whiteColor];
    [own addSubview:below];
    EAGLContext *const gl = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES1];
    [EAGLContext setCurrentContext:gl];
    NSArray *const formats = @[ @"", kEAGLColorFormatRGBA8, kEAGLColorFormatRGB565 ];
    NSArray *const names = @[ @"none", @"rgba8", @"rgb565", @"glkview", @"glkview565" ];
    NSArray *const told = @[ @"untold", @"opaque", @"not opaque" ];
    static NSMutableArray *views, *says;
    views = [NSMutableArray array];
    says = [NSMutableArray array];
    for (NSUInteger f = 0; f < 3; f++) {
        for (NSUInteger o = 0; o < 3; o++) {
            DPGroundView *const v = [[DPGroundView alloc] initWithFrame:CGRectMake(10 + 90 * (CGFloat)o, 40 + 90 * (CGFloat)f, 64, 64)];
            CAEAGLLayer *const layer = (CAEAGLLayer *)v.layer;
            if (o) v.opaque = o == 1;
            NSMutableDictionary *const asks = [NSMutableDictionary dictionaryWithObject:@NO forKey:kEAGLDrawablePropertyRetainedBacking];
            if (f) asks[kEAGLDrawablePropertyColorFormat] = formats[f];
            layer.drawableProperties = asks;
            [own addSubview:v];
            GLuint frame = 0, colour = 0;
            glGenFramebuffersOES(1, &frame);
            glGenRenderbuffersOES(1, &colour);
            glBindFramebufferOES(GL_FRAMEBUFFER_OES, frame);
            glBindRenderbufferOES(GL_RENDERBUFFER_OES, colour);
            [gl renderbufferStorage:GL_RENDERBUFFER_OES fromDrawable:layer];
            glFramebufferRenderbufferOES(GL_FRAMEBUFFER_OES, GL_COLOR_ATTACHMENT0_OES, GL_RENDERBUFFER_OES, colour);
            GLint bits = -1;
            glGetIntegerv(GL_ALPHA_BITS, &bits);
            glClearColor(0, 0.5f, 0, 0);
            glClear(GL_COLOR_BUFFER_BIT);
            unsigned char px[4] = {9, 9, 9, 9};
            glReadPixels(4, 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
            [gl presentRenderbuffer:GL_RENDERBUFFER_OES];
            [views addObject:v];
            [says addObject:[NSString stringWithFormat:@"alpha bits %d, read %d, view %d, layer %d", bits, px[3], v.opaque, layer.opaque]];
        }
    }
    // GLKView's formats, in its order: 0 is RGBA8888 and 1 RGB565.
    dlopen("/System/Library/Frameworks/GLKit.framework/GLKit", RTLD_NOW);
    static DPGroundPainter *painter;
    painter = [[DPGroundPainter alloc] init];
    EAGLContext *const second = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
    for (int f = 0; f < 2; f++) {
        for (NSUInteger o = 0; o < 3; o++) {
            UIView *const v = [[NSClassFromString(@"GLKView") alloc] initWithFrame:CGRectMake(10 + 90 * (CGFloat)o, 310 + 80 * (CGFloat)f, 64, 64)
                                                                          context:second];
            if (!v) break;
            [v performSelector:@selector(setDelegate:) withObject:painter];
            [v setDrawableColorFormat:f];
            if (o) v.opaque = o == 1;
            [own addSubview:v];
            [v display];
            [views addObject:v];
            [says addObject:[NSString stringWithFormat:@"view %d, layer %d", v.opaque, v.layer.opaque]];
        }
    }
    DPAfter(c, 0.8, ^{
        for (NSUInteger i = 0; i < views.count; i++) {
            UIView *const v = views[i];
            NSString *const name = [NSString stringWithFormat:@"fw.gles.ground.%@.%@", names[i / 3], told[i % 3]];
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"seen", DPJStr(seenAt(own, v.center)), @"says", DPJStr(says[i]), nil));
        }
        for (UIView *v in views) [v removeFromSuperview];
        [below removeFromSuperview];
        [EAGLContext setCurrentContext:nil];
    });
}
