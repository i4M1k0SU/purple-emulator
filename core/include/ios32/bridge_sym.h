// The name of an imported symbol, as the bridges ask about it.
//
// Servicing one trap asks "is this symbol X?" around a hundred times: the ObjC
// dispatch's own chain, then the chain inside whichever of the five bridges
// owns the symbol. On a std::string each of those questions is a strlen of the
// literal through a dyld stub plus a memcmp -- neither of which the compiler
// folds, because operator== takes the literal as a plain const char*.
//
// A profile of m32run servicing _strcmp put 75% of the whole bridge call in
// strlen/memcmp/operator== on symbol names, and 37% of a mixed run that was
// otherwise interpreting guest code. That is more than the shims, the guest
// string copies and the guest heap put together, and several times the cost of
// the work actually being asked for.
//
// The length and the leading eight bytes, taken once on arrival, settle nearly
// every one of those questions with two compares against constants folded from
// the literal. memcmp still decides the few that survive both, so the answer is
// exactly the one std::string would have given.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace ios32 {

// The first eight bytes of a name, little-endian, zero-padded. Padded rather
// than read wide: a std::string's buffer is only guaranteed to hold size()+1
// bytes, and half these names are shorter than the word.
constexpr uint64_t symWord(const char* s, size_t n) {
    uint64_t w = 0;
    for (size_t i = 0; i < n && i < 8; ++i) {
        w |= static_cast<uint64_t>(static_cast<unsigned char>(s[i])) << (8 * i);
    }
    return w;
}

// The two properties the match rests on. Padding, because a name shorter than
// the word must still compare equal to itself and must not depend on bytes
// past it; and truncation, because names that share their first eight bytes
// are common -- a guest can import twenty such pairs -- so the word can only
// ever be a filter, never the answer.
static_assert(symWord("_al", 3) == symWord("_al\0\0\0\0\0", 3), "pad, not read");
static_assert(symWord("_pthread_mutex_init", 19) ==
                  symWord("_pthread_mutex_lock", 19),
              "eight bytes is a filter, not an answer");
static_assert(symWord("_strncmp", 8) != symWord("_strncat", 8), "");
// And what Sym::pthreadPrefix rests on: eight bytes reach exactly "_pthread"
// and no further, so the gate cannot tell _pthread_mutex_ from _pthread_cond_
// and is a filter for the family rather than an answer about one call.
static_assert(symWord("_pthread_mutex_lock", 19) == symWord("_pthread", 8),
              "the word reaches _pthread and stops");
static_assert(symWord("_pthread_rwlock_init", 20) == symWord("_pthread", 8),
              "the rwlock family shares the same word");

class Sym {
public:
    explicit Sym(const std::string& name)
        : name_(name), word_(symWord(name.data(), name.size())) {}

    // Both constants come from the literal's type and contents, so a symbol
    // this is not costs two compares and no call.
    template <size_t N>
    bool operator==(const char (&lit)[N]) const {
        return name_.size() == N - 1 && word_ == symWord(lit, N - 1) &&
               __builtin_memcmp(name_.data(), lit, N - 1) == 0;
    }
    template <size_t N>
    bool operator!=(const char (&lit)[N]) const {
        return !(*this == lit);
    }
    // Whether the name begins with three underscores, which is what every
    // compiler-emitted helper -- libgcc's, compiler-rt's, the softfp VFP
    // forms -- begins with and what almost nothing else does. One mask and
    // one compare against the word already taken on arrival, so a block of
    // twenty such comparisons can be put at the head of a dispatch chain
    // without the symbols that are not helpers paying for it. The chain used
    // to spell this `size() > 4 && sym[0] == '_' && sym[1] == '_' && ...`,
    // which is four loads and four branches for the same answer.
    bool helperPrefix() const {
        return name_.size() > 4 && (word_ & 0xFFFFFFu) == 0x5F5F5Fu;
    }

    // Whether the name begins with "_pthread_". Every guest mutex and rwlock
    // operation does; nothing that is not a pthread call does. One compare
    // against the word already taken on arrival plus the underscore the word
    // cannot reach, which is what lets the block answering the guest's own
    // mutual exclusion sit at the head of dispatch's chain rather than a
    // hundred and ninety symbol comparisons into it. A guest's screen
    // transition can make four million bridge calls inside one guest call,
    // nearly all of them _pthread_mutex_lock / _unlock, so the chain in
    // front of the block was walked four million times to reach a place it
    // always reached.
    //
    // The length test is the family's own shortest name -- "_pthread_mutex_"
    // plus the shortest operation -- so the pthread symbols that are not this
    // family mostly stop on it rather than on the word.
    bool pthreadPrefix() const {
        return name_.size() >= 19 && word_ == symWord("_pthread", 8) &&
               name_[8] == '_';
    }

    // The libSystem spin locks, which are the same question asked with other
    // names: a lock word the guest hands in, and a wait for whoever holds it.
    // They used to be answered in libc_bridge by doing nothing at all -- so
    // two contexts could be inside one section -- and they cannot be answered
    // there, because a wait spun inside the bridge's own critical section
    // holds the lock the holder needs to reach its unlock. So they take
    // dispatchGuestMutex's path, and this is the gate that puts them on it.
    //
    // Eight bytes reach "_OSSpinL" and "_os_unfa", which is a filter and not
    // an answer: _os_unfair_lock_assert_owner shares the second and is not
    // one of these, and falls through the way anything else does.
    bool spinPrefix() const {
        return word_ == symWord("_OSSpinL", 8) ||
               word_ == symWord("_os_unfa", 8);
    }

    // Whether the name begins or ends with a literal, the length folded from
    // it as operator== folds it. std::string::compare(pos, n, const char*)
    // asks the same question with a strlen of the literal through a dyld stub
    // and a call into libc++, and GlesBridge::call asked it three times on
    // every GL call: the OES suffix, and the "_gl" prefix twice.
    template <size_t N>
    bool startsWith(const char (&lit)[N]) const {
        return name_.size() >= N - 1 && __builtin_memcmp(name_.data(), lit, N - 1) == 0;
    }
    template <size_t N>
    bool endsWith(const char (&lit)[N]) const {
        return name_.size() >= N - 1 &&
               __builtin_memcmp(name_.data() + name_.size() - (N - 1), lit, N - 1) == 0;
    }

    // For the one caller that matches against a table of const char*, where
    // there is no length to fold.
    bool operator!=(const char* other) const { return name_ != other; }

    // Everything else a symbol name is used for -- logging it, passing it to
    // the next bridge, taking a prefix off it -- goes to the string itself.
    operator const std::string&() const { return name_; }
    const std::string& str() const { return name_; }
    const char* c_str() const { return name_.c_str(); }
    size_t size() const { return name_.size(); }
    char operator[](size_t i) const { return name_[i]; }
    int compare(size_t pos, size_t n, const char* s) const {
        return name_.compare(pos, n, s);
    }
    size_t find(const char* s) const { return name_.find(s); }
    std::string substr(size_t pos, size_t n = std::string::npos) const {
        return name_.substr(pos, n);
    }

private:
    const std::string& name_;
    uint64_t word_;
};

}  // namespace ios32
