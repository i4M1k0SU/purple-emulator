#include "screen.h"

#include <notify.h>
#include <stdint.h>

static int stateOf(const char *name, int *token) {
    if (*token == -1 && notify_register_check(name, token) != NOTIFY_STATUS_OK) {
        *token = -1;
        return -1;
    }
    uint64_t state = 0;
    return notify_get_state(*token, &state) == NOTIFY_STATUS_OK ? state != 0 : -1;
}

int StandaloneScreenIsOff(void) {
    static int dark = -1, locked = -1;
    const int isDark = stateOf("com.apple.springboard.hasBlankedScreen", &dark);
    const int isLocked = stateOf("com.apple.springboard.lockstate", &locked);
    if (isDark == 1 || isLocked == 1) return 1;
    return isDark == 0 && isLocked == 0 ? 0 : -1;
}
