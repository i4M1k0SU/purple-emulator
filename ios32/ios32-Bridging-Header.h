// What the SwiftUI launcher needs from the emulator: the catalog, and the
// two verbs.
#import "guest_runtime.h"
// ...and where the windows it raises over a guest sit, which is a question the
// bridge has an answer in as well. Both sides read the one header.
#import "ios32/host_windows.h"
// ...and the one thing the crawler needs that Swift cannot spell: a real touch,
// made through UIKit's private setters. See CrawlTouch.h and GuestCrawler.swift.
// Only a build with the crawler has it (IOS32_CRAWLER=1); the default leaves
// all three files out.
#if IOS32_CRAWLER
#import "CrawlTouch.h"
#endif
