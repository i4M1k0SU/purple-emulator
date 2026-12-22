// The runner's decisions that need nothing of the system: which cases a run
// is made of and in what order, what the progress file says and what a
// launch after a death goes on from, how many lines of cases a file already
// holds, and the summary of a large line.
//
// Plain C, so that tests/checks/tooling.py builds this file for the host and
// holds it to what it decides; runner.m does the rest. The phases are
// devprobe.h's: 0 a launch case, 1 a running case, 2 a trap case, 3 a case
// of a launch of its own.

#ifndef DEVPROBE_RUNNER_CORE_H
#define DEVPROBE_RUNNER_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The positions in `phases` (the section's entries, in order) of the cases a
// run is made of, in the order they run: a run of cases is every launch case
// and then every running case, and a run of traps every trap case and nothing
// else; a case of a launch of its own is in neither. Returns how many, at
// most n, written to `order`.
size_t dp_run_order(const int *phases, size_t n, int traps, size_t *order);

// Whether a case is among those a launch asked for: its function's name
// begins with `only`, a '.' of `only` read as '_' (so "net.ifname" asks for
// net_ifname_index, as the lines it says are named). An empty or NULL
// `only` asks for none.
int dp_name_selected(const char *name, const char *only);

// The run of a launch that asked for `only`: of a build of traps, its trap
// cases asked for; of a build of cases, its launch cases asked for and then
// its running cases and cases of their own launch asked for, in the order of
// the section -- unless a case of its own launch is among them, when the run
// is that case, the first such, and nothing else, and *passedOver (where not
// NULL) says how many others were asked for and not run. With no `only` it
// is dp_run_order's run.
size_t dp_run_order_selected(const int *phases, const char *const *names, size_t n, int traps,
                             const char *only, size_t *order, size_t *passedOver);

// The value of "only=" in a URL's query ("a=1&only=fw.x&b", a leading '?'
// passed over), its %XX decoded, into `out`: 1 where there is one that is
// not empty, 0 otherwise (and `out` empty).
int dp_only_from_query(const char *query, char *out, size_t size);

// What a run asked for, as it goes into the names of its files:
// "devprobe-only-<this>.jsonl". Letters, digits, '.', '-' and '_' as they
// are, anything else '_'. Returns the length; `out` ends in a NUL.
size_t dp_only_stem(const char *only, char *out, size_t size);

// What a run has got to, written before each case and each step of one, and
// when a case is over. A launch that finds it goes on from there; a run that
// reaches its end removes it.
typedef struct {
    char bundle[128];  // the bundle identifier of the build that wrote it
    char uuid[40];     // and its executable's LC_UUID, as hex
    long position;     // the case: its position in the run order
    char entry[128];   // ...and its function's name
    long step;         // the step of it begun last, from 0; -1 before its first
    char name[256];    // that step's name
    int over;          // the case is over
} DPProgress;

// The file's text. Returns its length; `out` is cut short, and still ends in
// a NUL, where `size` is too small.
size_t dp_progress_format(const DPProgress *p, char *out, size_t size);
// 1, with *p filled, where `text` is a progress file of this format; 0
// otherwise.
int dp_progress_parse(const char *text, DPProgress *p);

typedef struct {
    int fresh;          // start afresh: the output emptied, the meta line said
    const char *why;    // ...and why, for the log ("" when there was no progress)
    size_t position;    // the position in the run order to go on from
    long skipThrough;   // the case there passes over its steps up to and
                        // including this one; -1 where it passes over none
    int died;           // a line is to say that something died...
    char diedName[256]; // ...under this name: the step's, or the case's,
    size_t diedAt;      // ...of the case at this position in the run order
} DPResume;

// What a launch does, given the progress file (NULL where there is none, or
// it could not be read), the running build's bundle identifier and UUID,
// whether the output it would go on writing is there, and the names of the
// cases of its run order. A run goes on only where all of that agrees; then
// a case that died in a step goes on after that step, one that died before
// its first step is passed over, and one that was over is followed by the
// next.
void dp_resume_decide(const DPProgress *p, int parsed, const char *bundle, const char *uuid,
                      int outputExists, const char *const *orderNames, size_t orderCount,
                      DPResume *out);

// A case run again after a death in its step `skipThrough` (-1 where it is
// not) passes over what its first run did: whether it runs its step
// numbered `step` (from 0), and whether it says a line it says when `begun`
// steps of it have begun -- not one its first run said, which is every line
// before the step after the one it died in.
int dp_step_runs(long step, long skipThrough);
int dp_line_said(long begun, long skipThrough);

// The lines of cases in a file's text since its last meta line: the lines
// that begin {"case": and end in } and a newline. A line cut short by a
// death in the middle of writing it is not one.
size_t dp_count_case_lines(const char *text, size_t length);

// FNV-1a of 64 bits: the summary a large line is said by in the log.
uint64_t dp_fnv1a64(const void *data, size_t n);

#ifdef __cplusplus
}
#endif

#endif
