#include "ios32/taken_names.h"

#include <algorithm>
#include <cstring>
#include <iterator>

namespace ios32 {
namespace {

struct TakenName {
    const char* class_name;
    const char* selector;
    unsigned version;
};

constexpr TakenName kTakenNames[] = {
#include "taken_names.inc"
};

}  // namespace

unsigned versionThatTook(const char* class_name, const char* selector) {
    const auto order = [=](const TakenName& row) {
        const int by_class = strcmp(row.class_name, class_name);
        return by_class ? by_class : strcmp(row.selector, selector);
    };
    const auto at = std::partition_point(std::begin(kTakenNames), std::end(kTakenNames),
                                         [&](const TakenName& row) { return order(row) < 0; });
    return at != std::end(kTakenNames) && !order(*at) ? at->version : 0;
}

}  // namespace ios32
