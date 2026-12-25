// The bundle this host's own files are in: its words, the library it ships, the
// note of its commit.
//
// The launcher's is the main bundle. In a standalone app that one is the app's,
// and the host is a library the add-on's package has once for all of them, with
// its files beside it (docs/standalone.md). So it is asked for by a class of the
// host's own, wherever that was loaded from.
#pragma once

#import <Foundation/Foundation.h>

namespace ios32 {

inline NSBundle* hostBundle() {
    // m32run has no such class, and of none the answer is the main bundle.
    return [NSBundle bundleForClass:NSClassFromString(@"Ios32Runtime")];
}

// A line of the host's Japanese, which is its key too, in the reader's language
// (ios32/Localizable.xcstrings).
inline NSString* hostWords(NSString* japanese) {
    return [hostBundle() localizedStringForKey:japanese value:nil table:nil];
}

}  // namespace ios32
