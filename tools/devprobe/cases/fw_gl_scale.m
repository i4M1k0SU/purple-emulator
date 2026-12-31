// The scale of an OpenGL ES view that nobody chose, that the app chose before the
// view was in a window and after, and what its storage comes out at (device). The
// numbers are the view's contentScaleFactor / the layer's contentsScale, and the
// storage's width.
//   fw.gl.scale.plain   a view without a -drawRect: of its own
//   fw.gl.scale.drawn   ...and one whose class has one, which UIKit gives the
//                       screen's scale as it goes into a window
//   fw.gl.scale.glk     ...and a GLKView, whose width is its -drawableWidth
//   fw.gl.scale.chosen  a scale chosen between two storages, and shown between:
//                       the first is still the one drawn into, the second is the
//                       chosen scale's

#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES1/gl.h>
#import <OpenGLES/ES1/glext.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

// GLKit is iOS 5's: the runner loads it for the case, and it is asked by name.
@interface UIView (DPScaleGLK)
- (NSInteger)drawableWidth;
- (void)bindDrawable;
- (void)setContext:(EAGLContext *)context;
@end

@interface DPScalePlainView : UIView
@end
@implementation DPScalePlainView
+ (Class)layerClass {
    return [CAEAGLLayer class];
}
@end

@interface DPScaleDrawnView : DPScalePlainView
@end
@implementation DPScaleDrawnView
- (void)drawRect:(CGRect)r {
}
@end

static NSMutableArray *s_said;
static EAGLContext *s_context;
static GLuint s_frame, s_colour;

static void saw(NSString *what, UIView *v) {
    GLint across = 0;
    if ([v respondsToSelector:@selector(bindDrawable)])
        across = (GLint)[v drawableWidth];
    else if (s_colour) glGetRenderbufferParameterivOES(GL_RENDERBUFFER_OES, GL_RENDERBUFFER_WIDTH_OES, &across);
    [s_said addObject:[NSString stringWithFormat:@"%@ %g/%g %d", what, v.contentScaleFactor, v.layer.contentsScale, across]];
}

static void store(UIView *v) {
    if ([v respondsToSelector:@selector(bindDrawable)]) {
        static EAGLContext *two;
        if (!two) two = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
        [v setContext:two];
        [v bindDrawable];
        return;
    }
    if (!s_context) s_context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES1];
    const BOOL set = [EAGLContext setCurrentContext:s_context];
    if (!set) return;
    if (!s_colour) {
        glGenFramebuffersOES(1, &s_frame);
        glGenRenderbuffersOES(1, &s_colour);
        glBindFramebufferOES(GL_FRAMEBUFFER_OES, s_frame);
        glBindRenderbufferOES(GL_RENDERBUFFER_OES, s_colour);
        glFramebufferRenderbufferOES(GL_FRAMEBUFFER_OES, GL_COLOR_ATTACHMENT0_OES, GL_RENDERBUFFER_OES, s_colour);
    }
    const BOOL stored = [s_context renderbufferStorage:GL_RENDERBUFFER_OES fromDrawable:(CAEAGLLayer *)v.layer];
    if (!stored) [s_said addObject:@"no storage"];
}

static void show(void) {
    glClearColor(0, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    const BOOL shown = [s_context presentRenderbuffer:GL_RENDERBUFFER_OES];
    if (!shown) [s_said addObject:@"not shown"];
}

static void drop(void) {
    if (s_colour) {
        glDeleteFramebuffersOES(1, &s_frame);
        glDeleteRenderbuffersOES(1, &s_colour);
    }
    s_colour = s_frame = 0;
}

static UIWindow *aWindow(void) {
    UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *root = [UIViewController new];
    w.rootViewController = root;
    w.windowLevel = 10;
    w.hidden = NO;
    return w;
}

static void both(DPCase *c, const char *name, Class kind) {
    s_said = [NSMutableArray array];
    UIWindow *w = aWindow();
    UIView *host = w.rootViewController.view;
    const CGRect small = CGRectMake(0, 0, 100, 60);
    UIView *none = [[kind alloc] initWithFrame:small];
    saw(@"none: made", none);
    store(none);
    saw(@"stored", none);
    [host addSubview:none];
    saw(@"in the window", none);
    store(none);
    saw(@"stored again", none);
    drop();
    for (int i = 0; i < 2; ++i) {
        UIView *one = [[kind alloc] initWithFrame:small];
        one.contentScaleFactor = i ? 2 : 1;
        saw(i ? @"two before: set" : @"one before: set", one);
        [host addSubview:one];
        saw(@"in the window", one);
        store(one);
        saw(@"stored", one);
        [one removeFromSuperview];
        [host addSubview:one];
        saw(@"in again", one);
        drop();
    }
    DPReport(c, name, YES, nil, DPJStr([s_said componentsJoinedByString:@"; "]));
    w.hidden = YES;
}

DP_CASE(fw_gl_scale_plain, device) { both(c, "fw.gl.scale.plain", [DPScalePlainView class]); }
DP_CASE(fw_gl_scale_drawn, device) { both(c, "fw.gl.scale.drawn", [DPScaleDrawnView class]); }

DP_CASE(fw_gl_scale_glk, device) {
    DPLoad("/System/Library/Frameworks/GLKit.framework/GLKit");
    Class const kind = NSClassFromString(@"GLKView");
    if (!kind) {
        DPSkip(c, "fw.gl.scale.glk", "no GLKit");
        return;
    }
    both(c, "fw.gl.scale.glk", kind);
}

DP_CASE(fw_gl_scale_chosen, device) {
    s_said = [NSMutableArray array];
    UIWindow *w = aWindow();
    UIView *v = [[DPScalePlainView alloc] initWithFrame:CGRectMake(0, 0, 100, 60)];
    store(v);
    saw(@"made", v);
    [w.rootViewController.view addSubview:v];
    show();
    v.contentScaleFactor = 2;
    saw(@"chosen", v);
    show();
    saw(@"shown", v);
    DPAfter(c, 0.3, ^{
        saw(@"a turn later", v);
        show();
        saw(@"shown again", v);
        store(v);
        saw(@"stored again", v);
        show();
        saw(@"and shown", v);
        drop();
        DPReport(c, "fw.gl.scale.chosen", YES, nil, DPJStr([s_said componentsJoinedByString:@"; "]));
        w.hidden = YES;
    });
}
