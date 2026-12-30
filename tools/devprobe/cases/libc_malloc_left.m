// What a block malloc hands out has in it before anybody has written there.
//
// The system's own frameworks have used and freed blocks of every small size
// by the time an app's first line runs, and malloc clears nothing. A program
// that reads a member it never set reads what they left.
//
// 32 blocks of each size are held together, at three moments: before main (a
// constructor of the app's), when the launch is said to have finished, and
// when the case runs. A line is libc.malloc.left.<moment>:<size> with, first,
// how many of the 32 are all zeros; then the first four blocks, a bit a word,
// the first word leftmost, 1 for one that is not zero (24 words at the most);
// then of how many of the 32 each of the first 24 words is not zero.

#import <UIKit/UIKit.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#import "devprobe.h"

enum { kBlocks = 32, kWords = 24, kMoments = 3 };
static const unsigned kSizes[] = {12, 24, 40, 56, 68, 88, 120, 160, 240, 400, 700, 2000};
enum { kSizeCount = sizeof kSizes / sizeof *kSizes };

static struct Left {
    unsigned char taken, clear;
    unsigned first[4];
    unsigned char words[kWords];
} left[kMoments][kSizeCount];

static void look(int moment) {
    if (left[moment][0].taken) return;
    for (unsigned s = 0; s < kSizeCount; s++) {
        struct Left *l = &left[moment][s];
        const unsigned whole = kSizes[s] / 4, shown = whole < kWords ? whole : kWords;
        unsigned *held[kBlocks];
        for (int i = 0; i < kBlocks; i++) held[i] = malloc(kSizes[s]);
        for (int i = 0; i < kBlocks; i++) {
            unsigned any = 0;
            for (unsigned w = 0; w < whole; w++) {
                if (!held[i][w]) continue;
                any = 1;
                if (w >= shown) continue;
                l->words[w]++;
                if (i < 4) l->first[i] |= 1u << w;
            }
            if (!any) l->clear++;
        }
        for (int i = 0; i < kBlocks; i++) free(held[i]);
        l->taken = 1;
    }
}

static id launched;

__attribute__((constructor)) static void beforeMain(void) {
    look(0);
    @autoreleasepool {
        launched = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                                     object:nil
                                                                      queue:nil
                                                                 usingBlock:^(NSNotification *n) { look(1); }];
    }
}

DP_CASE(libc_malloc_left, behaviour) {
    static const char *const moments[] = {"main", "launched", "later"};
    look(2);
    for (int m = 0; m < kMoments; m++)
        for (unsigned s = 0; s < kSizeCount; s++) {
            const struct Left *l = &left[m][s];
            const unsigned whole = kSizes[s] / 4, shown = whole < kWords ? whole : kWords;
            NSMutableString *said = [NSMutableString stringWithFormat:@"%u;", l->clear];
            for (int i = 0; i < 4; i++) {
                [said appendString:@" "];
                for (unsigned w = 0; w < shown; w++) [said appendString:l->first[i] >> w & 1 ? @"1" : @"0"];
            }
            [said appendString:@";"];
            for (unsigned w = 0; w < shown; w++) [said appendFormat:@" %u", l->words[w]];
            char name[64];
            snprintf(name, sizeof name, "libc.malloc.left.%s:%u", moments[m], kSizes[s]);
            DPReport(c, name, l->taken, nil, DPJStr(said));
        }
}
