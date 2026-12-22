// The sorts the bridge answers qsort, heapsort and their kin with, over an
// array in guest memory and with the guest's own comparator.
//
// Every comparison is a call into the guest, and on the main thread of a
// guest that sorts every frame the sorts were a ninth of everything it did: the
// unstable ones were a heapsort, which makes about 2 n log2 n comparisons
// whatever the input -- a sorted array included, which is what a game that
// sorts its sprites every frame mostly hands over. So qsort is the quicksort of
// Bentley and McIlroy ("Engineering a Sort Function", 1993), the family the BSD
// libc's qsort belongs to: about 1.1 n log2 n comparisons on a random array and
// under 3 n on a sorted one.
//
// Both are written against two callbacks, by index into the array:
//
//   cmp(i, j)   the comparator's answer for elements i and j where they lie,
//               negative, zero or positive. On a failure it sets `stop` and
//               answers zero; the sort then makes no further call and returns.
//   swap(i, j)  exchanges the two elements' bytes; i == j is allowed.
//
// What the guest sees, and why it is shaped this way: every comparison is
// between two elements that are in the array at the moment, the pivot
// included -- it is swapped to the front and compared there -- so the
// comparator is handed the real addresses libc would have handed it. One that
// looks at where its arguments live (a metadata table's reaches the row a
// token names) reads real memory and not a copy.
//
// Which of two equal elements ends up first is this algorithm's, not
// necessarily the device's: qsort makes no promise about it, and nothing here
// has been compared with the device's libc element for element.
#pragma once

#include <algorithm>
#include <cstdint>

namespace ios32 {

// How many partitions deep a quicksort of `n` elements goes before the rest
// of a range is heapsorted: twice log2 n, the bound introsort uses. A sorted,
// reversed, random or equal array never comes near it; it is there for the
// input built to defeat the pivot choice, which the guest controls.
inline uint32_t guestSortDepthBound(uint32_t n) {
    uint32_t log2 = 0;
    while (n > 1) {
        n >>= 1;
        ++log2;
    }
    return 2 * log2;
}

// Elements [lo, lo + n) heapsorted in place. What _heapsort and _heapsort_b
// are, and where a quicksort past its depth bound finishes a range.
template <class Cmp, class Swap>
void heapsortGuestRange(uint32_t lo, uint32_t n, Cmp& cmp, Swap& swap, const bool& stop) {
    auto less = [&](uint32_t i, uint32_t j) { return cmp(lo + i, lo + j) < 0; };
    auto sift = [&](uint32_t root, uint32_t end) {
        while (!stop) {
            uint32_t child = 2 * root + 1;
            if (child >= end) return;
            if (child + 1 < end && less(child, child + 1)) ++child;
            if (stop || !less(root, child)) return;
            swap(lo + root, lo + child);
            root = child;
        }
    };
    for (uint32_t i = n / 2; i-- > 0 && !stop;) sift(i, n);
    for (uint32_t end = n; end-- > 1 && !stop;) {
        swap(lo, lo + end);
        sift(0, end);
    }
}

// Elements [lo, lo + n) sorted by the Bentley-McIlroy quicksort, `depth`
// partitions at most before a range is heapsorted instead.
//
// - Below 7 elements, an insertion sort.
// - The pivot: the middle element up to 7, the median of the first, middle
//   and last up to 40, and above that the median of three medians of three
//   (the "ninther"). Swapped to the front, and every element is compared
//   against it there.
// - A three-way partition: elements equal to the pivot are gathered at both
//   ends as they are met and swapped into the middle after, so an array of
//   few distinct keys is sorted in a few passes and an array of one in one.
// - The smaller side recursed into and the larger iterated, so the host's
//   stack is log2 n frames deep at most.
//
// And the two guards a sort the guest controls the input of needs:
//
// - A partition that moved nothing -- no element was out of place and none
//   equalled the pivot -- is often an array that was sorted already, and an
//   insertion pass finishes that in n - 1 comparisons and about n moves,
//   which is how a sorted array costs under 3 n comparisons where the
//   partitions alone would cost n log2 n. But an insertion pass is n^2 / 4
//   moves on an array that merely partitioned cleanly, so it gives up after
//   n moves -- and then the partition goes on, from what the pass left
//   behind. The pass has moved elements: the pivot is no longer at the front.
//   What it has not done is move an element across the boundary the
//   partition found, because every element it carried left was smaller than
//   the ones it passed and the pivot is larger than everything below the
//   boundary. So the pivot is followed through the pass's swaps and put at
//   the boundary, and the two sides on either side of it are as the
//   partition left them, rearranged among themselves.
// - The depth bound: past it, the range is heapsorted, so no input costs
//   more than O(n log n) comparisons.
template <class Cmp, class Swap>
void quicksortGuestRange(uint32_t lo, uint32_t n, uint32_t depth, Cmp& cmp, Swap& swap,
                         const bool& stop) {
    // An insertion sort of [from, from + count), each element carried left
    // while the one before it is greater. Bounded by `moves` where that is
    // not zero; answers whether it finished. `followed` is moved with the
    // element it names.
    auto insertion = [&](uint32_t from, uint32_t count, uint32_t moves, uint32_t* followed) {
        for (uint32_t i = from + 1; i < from + count; ++i) {
            for (uint32_t j = i; j > from; --j) {
                const int order = cmp(j - 1, j);
                if (stop) return false;
                if (order <= 0) break;
                swap(j - 1, j);
                if (followed) {
                    if (*followed == j) *followed = j - 1;
                    else if (*followed == j - 1) *followed = j;
                }
                if (moves && --moves == 0) return false;
            }
        }
        return true;
    };
    // The median of three elements, by index.
    auto med3 = [&](uint32_t a, uint32_t b, uint32_t c) {
        if (cmp(a, b) < 0) {
            if (stop) return b;
            if (cmp(b, c) < 0) return b;
            if (stop) return b;
            return cmp(a, c) < 0 ? c : a;
        }
        if (stop) return b;
        if (cmp(b, c) > 0) return b;
        if (stop) return b;
        return cmp(a, c) < 0 ? a : c;
    };
    auto vecswap = [&](uint32_t a, uint32_t b, uint32_t count) {
        for (uint32_t k = 0; k < count; ++k) swap(a + k, b + k);
    };
    while (!stop && n > 1) {
        if (n < 7) {
            insertion(lo, n, 0, nullptr);
            return;
        }
        if (depth == 0) {
            heapsortGuestRange(lo, n, cmp, swap, stop);
            return;
        }
        --depth;
        const uint32_t end = lo + n;
        uint32_t m = lo + n / 2;
        if (n > 7) {
            uint32_t l = lo, h = end - 1;
            if (n > 40) {
                const uint32_t d = n / 8;
                l = med3(l, l + d, l + 2 * d);
                m = med3(m - d, m, m + d);
                h = med3(h - 2 * d, h - d, h);
            }
            m = med3(l, m, h);
        }
        if (stop) return;
        swap(lo, m);
        // [lo, a) equal to the pivot (which is at lo), [a, b) less,
        // (c, d] greater, (d, end) equal.
        uint32_t a = lo + 1, b = lo + 1, c = end - 1, d = end - 1;
        bool moved = false;
        for (;;) {
            while (b <= c) {
                const int order = cmp(b, lo);
                if (stop) return;
                if (order > 0) break;
                if (order == 0) {
                    moved = true;
                    swap(a, b);
                    ++a;
                }
                ++b;
            }
            while (b <= c) {
                const int order = cmp(c, lo);
                if (stop) return;
                if (order < 0) break;
                if (order == 0) {
                    moved = true;
                    swap(c, d);
                    --d;
                }
                --c;
            }
            if (b > c) break;
            swap(b, c);
            moved = true;
            ++b;
            --c;
        }
        uint32_t left_lo, left_n, right_lo, right_n;
        if (!moved) {
            // The pivot at lo, (lo, b) below it and [b, end) above it.
            uint32_t pivot = lo;
            if (insertion(lo, n, n, &pivot)) return;
            if (stop) return;
            swap(pivot, b - 1);
            left_lo = lo;
            left_n = b - 1 - lo;
            right_lo = b;
            right_n = end - b;
        } else {
            uint32_t s = std::min(a - lo, b - a);
            vecswap(lo, b - s, s);
            s = std::min(d - c, end - d - 1);
            vecswap(b, end - s, s);
            left_lo = lo;
            left_n = b - a;
            right_n = d - c;
            right_lo = end - right_n;
        }
        if (left_n <= right_n) {
            if (left_n > 1) quicksortGuestRange(left_lo, left_n, depth, cmp, swap, stop);
            lo = right_lo;
            n = right_n;
        } else {
            if (right_n > 1) quicksortGuestRange(right_lo, right_n, depth, cmp, swap, stop);
            lo = left_lo;
            n = left_n;
        }
    }
}

}  // namespace ios32
