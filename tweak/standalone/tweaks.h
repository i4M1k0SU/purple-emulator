// Which of the tweaks a jailbreak has installed are for a 32-bit app.
//
// A tweak is a library and, beside it, a property list of the same name whose
// `Filter` says what it is for. The jailbreak's own loader reads those and
// loads into a process what fits it. In a standalone app's that process is the
// host's, so a tweak of the app's 32 bits is not one it can load, and the host
// asks here instead and hands them to the guest (docs/addon.md, "Tweaks").
//
// Made to be read with ARC and without: the host is built without.
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The libraries in `directory` for the app of this identifier and executable
// that have 32-bit ARM code, by their paths, in the order of their names. A
// library with no filter is for nobody, and one that fits by a framework alone
// and has 64-bit code too is the jailbreak's loader's. `say` is told what was looked at and
// left, in words for the log.
NSArray<NSString *> *StandaloneTweaks(NSString *directory, NSString *identifier, NSString *executable,
                                      void (^say)(NSString *words));

NS_ASSUME_NONNULL_END
