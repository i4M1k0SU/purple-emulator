// What a GLKView's -snapshot is, and what -deleteDrawable leaves (device).
//   fw.glk.snapshot.<alpha>.<how>   <alpha> is what the frame was cleared with; <how> is
//                                   "delegate" or "drawRect", which of the two draws it
//   fw.glk.snapshot.current         with another context current, and which is afterwards
//   fw.glk.deleted                  the drawable's size after it was deleted, and a snapshot
// The view is 40 x 20 points. Its frame is red with the quarter at its top left green, and a
// snapshot is told by its size in points, its scale, its kind of alpha, and the colours in the
// middle of its four quarters: top left, top right, bottom left, bottom right.

#import <GLKit/GLKit.h>
#import <OpenGLES/ES2/gl.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

static GLfloat clearedWith = 1;
static int drawn;

static void drawAFrame(GLKView *view) {
    ++drawn;
    const GLint w = (GLint)view.drawableWidth, h = (GLint)view.drawableHeight;
    glDisable(GL_SCISSOR_TEST);
    glClearColor(clearedWith, 0, 0, clearedWith);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, h / 2, w / 2, h - h / 2);
    glClearColor(0, clearedWith, 0, clearedWith);
    glClear(GL_COLOR_BUFFER_BIT);
    glDisable(GL_SCISSOR_TEST);
}

@interface SnapshotDrawer : NSObject <GLKViewDelegate>
@end
@implementation SnapshotDrawer
- (void)glkView:(GLKView *)view drawInRect:(CGRect)rect { drawAFrame(view); }
@end
@interface SnapshotView : GLKView
@end
@implementation SnapshotView
- (void)drawRect:(CGRect)rect { drawAFrame(self); }
@end

static NSString *picture(UIImage *image) {
    if (!image) return @"nil";
    const size_t w = CGImageGetWidth(image.CGImage), h = CGImageGetHeight(image.CGImage);
    NSMutableData *const held = [NSMutableData dataWithLength:w * h * 4];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(held.mutableBytes, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(bitmap, CGRectMake(0, 0, w, h), image.CGImage);
    CGContextRelease(bitmap);
    CGColorSpaceRelease(space);
    NSMutableString *const says = [NSMutableString stringWithFormat:@"%gx%g at %g, %zux%zu, alpha %d, up %d:", image.size.width, image.size.height,
                                                                   image.scale, w, h, (int)CGImageGetAlphaInfo(image.CGImage), (int)image.imageOrientation];
    const unsigned char *const px = held.bytes;
    for (int i = 0; i < 4; ++i) {
        const unsigned char *const p = px + ((i / 2 * 2 + 1) * h / 4 * w + (i % 2 * 2 + 1) * w / 4) * 4;
        [says appendFormat:@" %d,%d,%d,%d", p[0], p[1], p[2], p[3]];
    }
    return says;
}

DP_CASE(fw_glk_snapshot, device) {
    UIWindow *const window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.rootViewController = [UIViewController new];
    [window makeKeyAndVisible];
    EAGLContext *const context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
    EAGLContext *const other = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
    SnapshotDrawer *const drawer = [SnapshotDrawer new];
    DPAfter(c, 0.5, ^{
        GLKView *last = nil;
        for (NSNumber *alpha in @[ @1, @0.5 ])
            for (Class kind in @[ [GLKView class], [SnapshotView class] ]) {
                clearedWith = alpha.floatValue;
                GLKView *const view = [[kind alloc] initWithFrame:CGRectMake(20, 40, 40, 20) context:context];
                if (kind == [GLKView class]) view.delegate = drawer;
                [window.rootViewController.view addSubview:view];
                drawn = 0;
                NSString *const first = picture(view.snapshot);
                const int by_snapshot = drawn;
                [view display];
                NSString *const after = picture(view.snapshot);
                NSString *const name = [NSString stringWithFormat:@"fw.glk.snapshot.%@.%@", alpha, kind == [GLKView class] ? @"delegate" : @"drawRect"];
                DPReport(c, name.UTF8String, YES, nil, DPJStr([NSString stringWithFormat:@"%@, drawn %d; after a display %@", first, by_snapshot, after]));
                last = view;
            }
        [EAGLContext setCurrentContext:other];
        NSString *const over = picture(last.snapshot);
        DPReport(c, "fw.glk.snapshot.current", YES, nil,
                 DPJStr([NSString stringWithFormat:@"%@, then %@", over, EAGLContext.currentContext == other ? @"the other" : EAGLContext.currentContext == context ? @"the view's" : @"none"]));
        [last deleteDrawable];
        NSString *const size = [NSString stringWithFormat:@"%dx%d", (int)last.drawableWidth, (int)last.drawableHeight];
        DPReport(c, "fw.glk.deleted", YES, nil, DPJStr([NSString stringWithFormat:@"%@, %@", size, picture(last.snapshot)]));
    });
    DPAfter(c, 1.5, ^{
        window.hidden = YES;
        DPReport(c, "fw.glk.over", YES, nil, @"true");
    });
}
