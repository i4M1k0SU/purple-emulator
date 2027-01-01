// Part of core/src/bridge/cg_bridge.mm: a font's table of characters, for a guest that reads it itself.
//
// An app that could not ask CoreText for a glyph yet read the font's own 'cmap', and what
// it knew to read was the format 4 subtable, the one for the characters of the basic
// plane. Today's Hiragino and PingFang and a few more have none: a format 12 one is all
// they hold. A board game takes the first subtable for a format 4 one without looking,
// and read so a format 12 one says for each character the glyph of its own number: the
// game's Japanese was drawn as other Japanese.
//
// So a table without one is given one, made out of the format 12 one and put where the
// directory's order has it, which is first in those fonts. The rest of the table is as
// the font has it, and no number of a glyph changes: the font it is asked of is the one
// the glyphs are drawn with.
#include <CoreFoundation/CoreFoundation.h>

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace ios32 {
namespace {

constexpr size_t kLongestPlainSubtable = 0xffff;  // its length is a 16-bit word

uint32_t bigWord(const std::vector<uint8_t>& t, size_t at, int bytes) {
    uint32_t v = 0;
    for (int i = 0; i < bytes; ++i) v = v << 8 | (at + i < t.size() ? t[at + i] : 0);
    return v;
}

void putHalf(std::vector<uint8_t>& t, size_t v) {
    t.push_back(static_cast<uint8_t>(v >> 8));
    t.push_back(static_cast<uint8_t>(v));
}

// Characters that follow one another and whose glyphs do.
struct CharacterRun {
    uint32_t first, last, glyph;
};

// The runs of the basic plane in a format 12 subtable, in order; none when its groups
// are not, or not all there.
std::vector<CharacterRun> runsOfTheBasicPlane(const std::vector<uint8_t>& table, size_t at) {
    std::vector<CharacterRun> runs;
    const uint32_t groups = bigWord(table, at + 12, 4);
    if (at + 16 + 12 * size_t{groups} > table.size()) return {};
    for (uint32_t i = 0; i < groups; ++i) {
        const size_t g = at + 16 + 12 * size_t{i};
        const uint32_t first = bigWord(table, g, 4), glyph = bigWord(table, g + 8, 4);
        const uint32_t last = std::min<uint32_t>(bigWord(table, g + 4, 4), 0xfffe);
        if (first > 0xfffe) break;
        if (last < first || (!runs.empty() && first <= runs.back().last)) return {};
        CharacterRun* const before = runs.empty() ? nullptr : &runs.back();
        if (before && first == before->last + 1 && glyph == before->glyph + (first - before->first)) before->last = last;
        else runs.push_back({first, last, glyph});
    }
    return runs;
}

// A format 4 subtable of those runs, as short as the format lets it be; empty when it
// would be longer than one can say.
//
// A segment is eight bytes and tells a run by the distance from its characters to its
// glyphs, or two bytes more for every character from its first to its last and tells
// any number of runs, the characters between them as missing. `closed` is the shortest
// for the runs up to one, `open` the shortest in which that one ends a segment of the
// second kind.
std::vector<uint8_t> plainSubtableOf(const std::vector<CharacterRun>& runs) {
    const size_t n = runs.size();
    std::vector<size_t> closed(n + 1, 0), open(n + 1, SIZE_MAX / 2);
    std::vector<bool> goes_on(n + 1, false);
    for (size_t i = 1; i <= n; ++i) {
        const CharacterRun& r = runs[i - 1];
        open[i] = closed[i - 1] + 8 + 2 * size_t{r.last - r.first + 1};
        if (i > 1) {
            const size_t longer = open[i - 1] + 2 * size_t{r.last - runs[i - 2].last};
            goes_on[i] = longer < open[i];
            open[i] = std::min(open[i], longer);
        }
        closed[i] = std::min(closed[i - 1] + 8, open[i]);
    }
    if (!n || closed[n] + 24 > kLongestPlainSubtable) return {};

    std::vector<std::pair<size_t, size_t>> segments;  // the first run of each and the one after its last
    for (size_t i = n; i;) {
        size_t from = i;
        if (closed[i] != closed[i - 1] + 8)
            while (goes_on[from]) --from;
        segments.push_back({from - 1, i});
        i = from - 1;
    }
    std::reverse(segments.begin(), segments.end());

    const size_t count = segments.size() + 1;  // and the one for U+FFFF, which the format asks for
    std::vector<uint8_t> ends, starts, distances, places, glyphs;
    for (size_t s = 0; s < segments.size(); ++s) {
        const auto [from, to] = segments[s];
        const CharacterRun& first = runs[from];
        const bool listed = closed[to] != closed[from] + 8;
        putHalf(starts, first.first);
        putHalf(ends, runs[to - 1].last);
        putHalf(distances, listed ? 0 : first.glyph - first.first);
        putHalf(places, listed ? 2 * (count - s) + glyphs.size() : 0);
        if (!listed) continue;
        uint32_t next = first.first;
        for (size_t i = from; i < to; ++i) {
            for (; next < runs[i].first; ++next) putHalf(glyphs, 0);
            for (; next <= runs[i].last; ++next) putHalf(glyphs, runs[i].glyph + (next - runs[i].first));
        }
    }
    putHalf(starts, 0xffff), putHalf(ends, 0xffff), putHalf(distances, 1), putHalf(places, 0);

    size_t power = 1, log = 0;
    for (; power * 2 <= count; power *= 2) ++log;
    std::vector<uint8_t> t;
    for (const size_t v : {size_t{4}, 16 + 8 * count + glyphs.size(), size_t{0}, 2 * count, 2 * power, log,
                           2 * (count - power)})
        putHalf(t, v);
    t.insert(t.end(), ends.begin(), ends.end());
    putHalf(t, 0);
    for (const auto* part : {&starts, &distances, &places, &glyphs}) t.insert(t.end(), part->begin(), part->end());
    return t;
}

// What a guest is given for a font's 'cmap': `table` itself, which is taken, or one with
// a subtable more.
CFDataRef withAPlainCharacterTable(CFDataRef table) {
    static const char* const asked = getenv("IOS32_CHARACTER_TABLE");
    if (!table || (asked && strcmp(asked, "0") == 0)) return table;
    const uint8_t* const bytes = CFDataGetBytePtr(table);
    const std::vector<uint8_t> t(bytes, bytes + CFDataGetLength(table));
    const uint32_t count = bigWord(t, 2, 2);
    if (t.size() < 4 + 8 * size_t{count}) return table;
    size_t wide = 0;
    uint32_t place = 0;  // where (0, 3), Unicode's basic plane, goes among them
    for (uint32_t i = 0; i < count; ++i) {
        const size_t r = 4 + 8 * size_t{i}, at = bigWord(t, r + 4, 4);
        const uint32_t platform = bigWord(t, r, 2), encoding = bigWord(t, r + 2, 2), format = bigWord(t, at, 2);
        if (platform == 0 && encoding < 3) place = i + 1;
        if (platform != 0 && (platform != 3 || (encoding != 1 && encoding != 10))) continue;
        if (format == 4) return table;
        if (format == 12) wide = at;
    }
    if (!wide) return table;
    const std::vector<uint8_t> plain = plainSubtableOf(runsOfTheBasicPlane(t, wide));
    if (plain.empty()) return table;

    std::vector<uint8_t> told;
    const size_t after = (t.size() + 8 + 3) & ~size_t{3};
    told.reserve(after + plain.size());
    putHalf(told, bigWord(t, 0, 2));
    putHalf(told, count + 1);
    for (uint32_t i = 0; i <= count; ++i) {
        if (i == place) putHalf(told, 0), putHalf(told, 3), putHalf(told, after >> 16), putHalf(told, after);
        if (i == count) break;
        const size_t r = 4 + 8 * size_t{i}, at = bigWord(t, r + 4, 4) + 8;
        putHalf(told, bigWord(t, r, 2)), putHalf(told, bigWord(t, r + 2, 2)), putHalf(told, at >> 16), putHalf(told, at);
    }
    told.insert(told.end(), t.begin() + 4 + 8 * size_t{count}, t.end());
    told.resize(after);
    told.insert(told.end(), plain.begin(), plain.end());
    CFRelease(table);
    return CFDataCreate(kCFAllocatorDefault, told.data(), static_cast<CFIndex>(told.size()));
}

}  // namespace
}  // namespace ios32
