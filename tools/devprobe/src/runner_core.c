// See runner_core.h.

#include "runner_core.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { kPhaseLaunch = 0, kPhaseRunning = 1, kPhaseTrap = 2, kPhaseAlone = 3 };

#define DP_PROGRESS_HEADER "devprobe-progress 1"

size_t dp_run_order(const int *phases, size_t n, int traps, size_t *order) {
    return dp_run_order_selected(phases, NULL, n, traps, NULL, order, NULL);
}

int dp_name_selected(const char *name, const char *only) {
    if (!name || !only || !only[0]) return 0;
    for (size_t i = 0; only[i]; i++) {
        if (!name[i]) return 0;
        if (only[i] == name[i]) continue;
        if (only[i] == '.' && name[i] == '_') continue;
        return 0;
    }
    return 1;
}

size_t dp_run_order_selected(const int *phases, const char *const *names, size_t n, int traps,
                             const char *only, size_t *order, size_t *passedOver) {
    const int all = !only || !only[0];
    size_t count = 0;
    if (passedOver) *passedOver = 0;
#define DP_ASKED(i) (all || (names && dp_name_selected(names[i], only)))
    if (traps) {
        for (size_t i = 0; i < n; i++)
            if (phases[i] == kPhaseTrap && DP_ASKED(i)) order[count++] = i;
        return count;
    }
    for (size_t i = 0; i < n; i++)
        if (phases[i] == kPhaseLaunch && DP_ASKED(i)) order[count++] = i;
    for (size_t i = 0; i < n; i++)
        if ((phases[i] == kPhaseRunning || (!all && phases[i] == kPhaseAlone)) && DP_ASKED(i))
            order[count++] = i;
#undef DP_ASKED
    // A case of a launch of its own is that launch's one case.
    for (size_t k = 0; k < count; k++) {
        if (phases[order[k]] != kPhaseAlone) continue;
        if (passedOver) *passedOver = count - 1;
        order[0] = order[k];
        return 1;
    }
    return count;
}

static int hexValue(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

int dp_only_from_query(const char *query, char *out, size_t size) {
    if (!out || !size) return 0;
    out[0] = 0;
    if (!query) return 0;
    if (*query == '?') query++;
    for (const char *p = query; *p;) {
        const char *end = p;
        while (*end && *end != '&' && *end != '#') end++;
        if ((size_t)(end - p) > 5 && strncmp(p, "only=", 5) == 0) {
            size_t o = 0;
            for (const char *q = p + 5; q < end && o + 1 < size; q++) {
                if (*q == '%' && q + 2 < end && hexValue(q[1]) >= 0 && hexValue(q[2]) >= 0) {
                    out[o++] = (char)(hexValue(q[1]) * 16 + hexValue(q[2]));
                    q += 2;
                } else {
                    out[o++] = *q;
                }
            }
            out[o] = 0;
            return o > 0;
        }
        if (!*end || *end == '#') break;
        p = end + 1;
    }
    return 0;
}

size_t dp_only_stem(const char *only, char *out, size_t size) {
    if (!out || !size) return 0;
    size_t o = 0;
    for (const char *p = only ? only : ""; *p && o + 1 < size; p++) {
        const char c = *p;
        const int kept = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                         c == '.' || c == '-' || c == '_';
        out[o++] = kept ? c : '_';
    }
    out[o] = 0;
    return o;
}

// A name on one line: a line break in it would end the field.
static void oneLine(char *dst, size_t size, const char *src) {
    size_t i = 0;
    for (; src && src[i] && i + 1 < size; i++) dst[i] = (src[i] == '\n' || src[i] == '\r') ? ' ' : src[i];
    dst[i] = 0;
}

size_t dp_progress_format(const DPProgress *p, char *out, size_t size) {
    char bundle[sizeof p->bundle], uuid[sizeof p->uuid], entry[sizeof p->entry], name[sizeof p->name];
    oneLine(bundle, sizeof bundle, p->bundle);
    oneLine(uuid, sizeof uuid, p->uuid);
    oneLine(entry, sizeof entry, p->entry);
    oneLine(name, sizeof name, p->name);
    int n = snprintf(out, size,
                     DP_PROGRESS_HEADER "\nbundle %s\nuuid %s\nposition %ld\nentry %s\nstep %ld\nname %s\nover %d\n",
                     bundle, uuid, p->position, entry, p->step, name, p->over ? 1 : 0);
    return n < 0 ? 0 : (size_t)n;
}

// The value of `key` on a line of its own ("key value\n"), copied into dst;
// 0 where there is no such line.
static int field(const char *text, const char *key, char *dst, size_t size) {
    const size_t klen = strlen(key);
    for (const char *line = text; line && *line;) {
        const char *end = strchr(line, '\n');
        const size_t len = end ? (size_t)(end - line) : strlen(line);
        if (len > klen && strncmp(line, key, klen) == 0 && line[klen] == ' ') {
            size_t vlen = len - klen - 1;
            if (vlen >= size) vlen = size - 1;
            memcpy(dst, line + klen + 1, vlen);
            dst[vlen] = 0;
            return 1;
        }
        if (len == klen && strncmp(line, key, klen) == 0) {
            // "key" alone: an empty value.
            dst[0] = 0;
            return 1;
        }
        line = end ? end + 1 : NULL;
    }
    return 0;
}

static int number(const char *text, const char *key, long *v) {
    char buf[32];
    if (!field(text, key, buf, sizeof buf) || !buf[0]) return 0;
    char *end = NULL;
    *v = strtol(buf, &end, 10);
    return end && *end == 0;
}

int dp_progress_parse(const char *text, DPProgress *p) {
    memset(p, 0, sizeof *p);
    if (!text || strncmp(text, DP_PROGRESS_HEADER "\n", sizeof DP_PROGRESS_HEADER) != 0) return 0;
    long over = 0;
    if (!field(text, "bundle", p->bundle, sizeof p->bundle) || !field(text, "uuid", p->uuid, sizeof p->uuid) ||
        !number(text, "position", &p->position) || !field(text, "entry", p->entry, sizeof p->entry) ||
        !number(text, "step", &p->step) || !field(text, "name", p->name, sizeof p->name) ||
        !number(text, "over", &over))
        return 0;
    if (p->position < 0 || p->step < -1) return 0;
    p->over = over != 0;
    return 1;
}

static void fresh(DPResume *out, const char *why) {
    memset(out, 0, sizeof *out);
    out->fresh = 1;
    out->why = why;
    out->skipThrough = -1;
}

void dp_resume_decide(const DPProgress *p, int parsed, const char *bundle, const char *uuid,
                      int outputExists, const char *const *orderNames, size_t orderCount,
                      DPResume *out) {
    if (!p) { fresh(out, ""); return; }
    if (!parsed) { fresh(out, "the progress file could not be read"); return; }
    if (!outputExists) { fresh(out, "the output the progress was of is not there"); return; }
    if (strcmp(p->bundle, bundle ? bundle : "") != 0) { fresh(out, "the progress is another bundle's"); return; }
    if (strcmp(p->uuid, uuid ? uuid : "") != 0) { fresh(out, "the progress is another build's"); return; }
    if ((size_t)p->position >= orderCount || strcmp(orderNames[p->position], p->entry) != 0)
        { fresh(out, "the progress names a case this build does not run there"); return; }
    memset(out, 0, sizeof *out);
    out->why = "";
    out->skipThrough = -1;
    if (p->over) {
        // Over, and the next not begun: nothing died.
        out->position = (size_t)p->position + 1;
    } else if (p->step >= 0) {
        // In a step: that step died, and the case goes on after it.
        out->position = (size_t)p->position;
        out->skipThrough = p->step;
        out->died = 1;
        out->diedAt = (size_t)p->position;
        oneLine(out->diedName, sizeof out->diedName, p->name[0] ? p->name : p->entry);
    } else {
        // Before its first step: the case died, and the next goes on.
        out->position = (size_t)p->position + 1;
        out->died = 1;
        out->diedAt = (size_t)p->position;
        oneLine(out->diedName, sizeof out->diedName, p->entry);
    }
}

int dp_step_runs(long step, long skipThrough) { return step > skipThrough; }

int dp_line_said(long begun, long skipThrough) { return begun > skipThrough; }

static int startsWith(const char *s, size_t len, const char *prefix) {
    const size_t n = strlen(prefix);
    return len >= n && memcmp(s, prefix, n) == 0;
}

size_t dp_count_case_lines(const char *text, size_t length) {
    size_t count = 0;
    size_t at = 0;
    while (at < length) {
        const char *line = text + at;
        const char *nl = memchr(line, '\n', length - at);
        if (!nl) break;  // cut short: no line
        const size_t len = (size_t)(nl - line);
        if (startsWith(line, len, "{\"meta\":")) {
            count = 0;
        } else if (startsWith(line, len, "{\"case\":") && line[len - 1] == '}') {
            count++;
        }
        at += len + 1;
    }
    return count;
}

uint64_t dp_fnv1a64(const void *data, size_t n) {
    uint64_t h = 0xcbf29ce484222325ull;
    const unsigned char *p = data;
    for (size_t i = 0; i < n; i++) {
        h ^= p[i];
        h *= 0x100000001b3ull;
    }
    return h;
}
