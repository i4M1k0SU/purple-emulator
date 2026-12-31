// What a call between a free and the next request of the same size does to
// which block comes back: malloc keeps the block freed last at hand
// (libc.malloc.again), and a guest that takes a copy of a list from a method of
// its own twice in a line, `[a list].begin()` and `[a list].end()`, compares
// two addresses that are one only where the second copy is given the first
// one's block.
//
// Each kind is asked once before it is counted, so that a method's first look-up
// is not among the 32.
#import "../src/devprobe.h"

#import <Foundation/Foundation.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES1/gl.h>
#import <OpenGLES/ES1/glext.h>
#import <UIKit/UIKit.h>

#include <stdlib.h>

typedef struct {
    int a, b, c, d, e;
} FiveInts;

@interface DPMallocSends : NSObject
- (int)number;
- (FiveInts)numbers;
@end
@interface DPMallocSendsBelow : DPMallocSends
@end
@implementation DPMallocSends
- (int)number {
    return 7;
}
- (FiveInts)numbers {
    return (FiveInts){1, 2, 3, 4, 5};
}
@end
@implementation DPMallocSendsBelow
- (int)number {
    return [super number] + 1;
}
@end

static void *(*volatile sendsMalloc)(size_t) = malloc;
static void (*volatile sendsFree)(void *) = free;
static volatile int sendsSum;

DP_CASE(libc_malloc_sends, behaviour) {
    static const size_t sizes[] = {4, 12, 24, 40, 84, 200, 600, 4000};
    DPMallocSends *mine = [DPMallocSends new], *below = [DPMallocSendsBelow new];
    NSArray *list = [NSArray arrayWithObjects:@"a", @"b", nil];
    NSObject *plain = [NSObject new];
    UIView *view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 50, 50)];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    static float corners[] = {0, 0, 1, 0, 0, 1};
    static GLuint texture, frame;
    EAGLContext *gl = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES1];
    [EAGLContext setCurrentContext:gl];
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 64, 64, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffersOES(1, &frame);
    glBindFramebufferOES(GL_FRAMEBUFFER_OES, frame);
    glFramebufferTexture2DOES(GL_FRAMEBUFFER_OES, GL_COLOR_ATTACHMENT0_OES, GL_TEXTURE_2D, texture, 0);
    glBindTexture(GL_TEXTURE_2D, 0);
    glEnableClientState(GL_VERTEX_ARRAY);
    void (^calls[])(void) = {
        ^{ sendsSum += [mine number]; },
        ^{ sendsSum += [mine numbers].e; },
        ^{ sendsSum += [below number]; },
        ^{ sendsSum += [mine isKindOfClass:[DPMallocSends class]]; },
        ^{ CFRelease(CFRetain((__bridge CFTypeRef)mine)); },
        ^{ sendsSum += (int)[plain hash]; },
        ^{ sendsSum += (int)list.count; },
        ^{ sendsSum += (int)[NSDate timeIntervalSinceReferenceDate]; },
        ^{ sendsSum += (int)[[UIDevice currentDevice] orientation]; },
        ^{ sendsSum += (int)view.frame.size.width; },
        ^{ view.center = CGPointMake(sendsSum & 63, 5); },
        ^{ view.alpha = (sendsSum & 1) ? 0.5f : 1.0f; sendsSum++; },
        ^{ view.hidden = !view.hidden; },
        ^{ [view setNeedsDisplay]; },
        ^{ sendsSum += (int)[defaults integerForKey:@"nothing of that name"]; },
        ^{ sendsSum += (int)[@"12" intValue]; },
        ^{ sendsSum += [@"one" isEqualToString:@"two"]; },
        ^{ glColor4f(1, 0, 0, 1); glLoadIdentity(); },
        ^{ glBindTexture(GL_TEXTURE_2D, texture); glBindTexture(GL_TEXTURE_2D, 0); },
        ^{ glVertexPointer(2, GL_FLOAT, 0, corners); glDrawArrays(GL_TRIANGLES, 0, 3); },
    };
    NSArray *names = [NSArray arrayWithObjects:@"own", @"ownStruct", @"ownSuper", @"ownInherited", @"retain",
                                               @"object", @"count", @"date", @"device", @"frame", @"center",
                                               @"alpha", @"hidden", @"display", @"defaults", @"intValue",
                                               @"isEqual", @"glState", @"glBind", @"glDraw", nil];
    for (unsigned s = 0; s < sizeof sizes / sizeof *sizes; s++) {
        const size_t n = sizes[s];
        NSMutableDictionary *same = [NSMutableDictionary dictionary];
        for (unsigned k = 0; k < sizeof calls / sizeof *calls; k++) {
            calls[k]();
            int came = 0;
            for (int round = 0; round < 32; round++) {
                void *p = sendsMalloc(n);
                sendsFree(p);
                calls[k]();
                void *q = sendsMalloc(n);
                came += q == p;
                sendsFree(q);
            }
            [same setObject:DPJInt(came) forKey:[names objectAtIndex:k]];
        }
        char name[48];
        snprintf(name, sizeof name, "libc.malloc.sends:%zu", n);
        DPReport(c, name, YES, nil, same);
    }
    glBindFramebufferOES(GL_FRAMEBUFFER_OES, 0);
    glDeleteFramebuffersOES(1, &frame);
    glDeleteTextures(1, &texture);
    [EAGLContext setCurrentContext:nil];
}
