// Put in front of core/src/metal_gl.mm and core/src/bridge/gles_bridge.mm when
// they are built for a Mac to be run by tools/metal_gl_check.mm.
//
// Both are whole on iOS alone: elsewhere the one is stubs and the other answers
// nothing, because OpenGLES is an iOS framework. The Metal half of them asks
// nothing of iOS but some types, so what a Mac has is included first, while
// this is still a Mac, and TARGET_OS_IPHONE is said after it. The OpenGLES
// headers are the simulator SDK's, which the Makefile puts on the include path.
#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <TargetConditionals.h>

#include <algorithm>

#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1

// The OpenGL ES arm of each entry point is compiled and never taken: the check
// turns Metal on before it calls anything. There is no OpenGLES to link, so
// each function its headers declare is weak, and null here -- said in place of
// the deprecation every one of them carries.
#import <OpenGLES/EAGL.h>
#include <OpenGLES/OpenGLESAvailability.h>
#undef OPENGLES_DEPRECATED
#define OPENGLES_DEPRECATED(...) __attribute__((weak_import))
#include <OpenGLES/ES2/gl.h>
#include <OpenGLES/ES2/glext.h>
#include <OpenGLES/ES3/gl.h>
#include <OpenGLES/ES3/glext.h>
