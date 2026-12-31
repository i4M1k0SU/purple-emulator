#pragma once

#include <cmath>
#include <cstddef>
#include <vector>

namespace ios32 {

// Which of the keyboard's notifications an app of the era is told.
//
// Its iOS posted one set for each change of the keyboard: willChangeFrame and
// willShow, or willHide, and the two of what it did once it was there. A move from
// one text field to the next was a set of its own, and in a web page the keyboard was
// said to go and then to come, whatever the next field was. Today's UIKit posts up to
// four sets for one move, all with the same frame or the last with another, and in a
// page says nothing of its going. An app that makes room at each willShow and takes it
// back at each willHide ends with the room of every set there was. Measured with
// tools/devprobe/cases/fw_keyboard_told.m; see docs/uikit.md, "What an app hears of the
// keyboard".
//
// Asked with every one of UIKit's, in order, on the main thread. Holds nothing it is
// given: `whose` is compared and never read.
class KeyboardTold {
public:
    enum class Note { WillChange, WillShow, WillHide, DidChange, DidShow, DidHide };
    struct Frame {
        double x = 0, y = 0, w = 0, h = 0;
        bool is(const Frame& o) const {
            return std::fabs(x - o.x) < 0.5 && std::fabs(y - o.y) < 0.5 && std::fabs(w - o.w) < 0.5 &&
                   std::fabs(h - o.h) < 0.5;
        }
    };
    struct Answer {
        // Whether the app is told this one.
        bool told = false;
        // Whether it is to be told first that the keyboard went, which was at `from`: the
        // four of a set, one after another.
        bool gone_first = false;
        Frame from;
        // Whether it ended at `end` for the app, and not where UIKit's own frame says.
        bool elsewhere = false;
        Frame end;
    };

    // One of UIKit's: the keyboard's frame at its end, whether that is on the screen,
    // whose keyboard it is, and whether that is a web page's.
    Answer hears(Note note, const Frame& end, bool seen, const void* whose, bool in_a_page) {
        switch (note) {
            case Note::WillChange: return begins(kChange, seen, end, whose, in_a_page);
            case Note::WillShow: return begins(kItself, true, end, whose, in_a_page);
            case Note::WillHide: return begins(kItself, false, end, whose, in_a_page);
            case Note::DidChange: return ends(kChange, seen, end);
            case Note::DidShow: return ends(kItself, true, end);
            case Note::DidHide: return ends(kItself, false, end);
        }
        return {};
    }

private:
    enum : unsigned { kChange = 1, kItself = 2 };
    // A set the app is being told: what is still to come of it once the keyboard is there.
    struct Set {
        bool shows = false;
        Frame end;
        unsigned owed = 0;
    };

    Answer begins(unsigned which, bool shows, const Frame& end, const void* whose, bool in_a_page) {
        Answer answer;
        // The first of a set: another than the one under way, or that one's over again.
        if (!heard_ || (heard_ & which) || shows != shows_ || !end.is(end_)) {
            heard_ = 0;
            shows_ = shows;
            end_ = end;
            const bool same_keyboard = up_ && whose == whose_;
            told_ = shows ? !(same_keyboard && end.is(up_at_)) : up_ || on_screen_;
            if (told_ && shows && same_keyboard && in_a_page) {
                answer.gone_first = true;
                answer.from = up_at_;
                owed_.clear();
            }
            if (told_) owed_.push_back({shows, end, kChange | kItself});
        }
        heard_ |= which;
        if (told_) on_screen_ = shows;
        if (told_ && which == kItself) {
            up_ = shows;
            up_at_ = end;
            whose_ = shows ? whose : nullptr;
        }
        answer.told = told_;
        return answer;
    }

    // What UIKit says once the keyboard is there belongs to the first set the app was
    // told that is still owed it; one of a set the app was not told is nobody's. A going
    // that is cut short by the next coming ends, for UIKit of iOS 27, where the keyboard
    // was: it is the end of the going all the same, which the app was told the place of.
    Answer ends(unsigned which, bool shows, const Frame& end) {
        Answer answer;
        for (const bool here : {true, false}) {
            for (size_t i = 0; i < owed_.size() && !answer.told; ++i) {
                Set& set = owed_[i];
                if (!(set.owed & which)) continue;
                if (here ? set.shows != shows || !set.end.is(end) : which == kItself && set.shows != shows) continue;
                answer.told = true;
                answer.elsewhere = !here;
                answer.end = set.end;
                set.owed &= ~which;
                if (!set.owed) owed_.erase(owed_.begin(), owed_.begin() + static_cast<std::ptrdiff_t>(i) + 1);
            }
        }
        return answer;
    }

    // The set under way: which of its two beginnings came, whether it is a show, where it
    // ends, and whether the app is told it.
    unsigned heard_ = 0;
    bool shows_ = false;
    Frame end_;
    bool told_ = false;
    std::vector<Set> owed_;
    // What the app was told last: that a keyboard is up, where, and whose; and that one is
    // on the screen, which a floating keyboard is without having been shown.
    bool up_ = false;
    Frame up_at_;
    const void* whose_ = nullptr;
    bool on_screen_ = false;
};

}  // namespace ios32
