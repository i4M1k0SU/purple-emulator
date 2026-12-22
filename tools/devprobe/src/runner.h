// The runner's side, which main.m calls; cases use devprobe.h alone.

#import <Foundation/Foundation.h>

// Opens <stem>.jsonl in NSTemporaryDirectory() and in Documents -- the stem
// "devprobe", or "devprobe-traps" in a build of traps -- and either writes
// the line that says what ran, {"meta": "devprobe", "runs": ..., ...}, or,
// where the progress file says a run of this build died before its end,
// appends to it what died and {"resume": ...} and goes on from there.
//
// A launch may ask for some of the cases alone: `only=NAME` in the query of
// the URL it was opened with (launchURL, nil where there was none), or else
// the first line of Documents/devprobe-only. Its run is the cases whose
// functions' names begin with NAME, a '.' read as '_' (runner_core.h), its
// stem has "-only-NAME" after it, and its meta line says "only" and the
// cases it runs, "entries". A case of a launch of its own (DP_ALONE_CASE)
// runs only so, and alone. Documents/devprobe-only is removed when the run
// it asked for reaches its end.
void DPOpenOutput(NSURL *launchURL);
// What this launch asked for (`only`), or nil for a run of every case.
NSString *DPAskedFor(void);
// Every DP_LAUNCH_CASE of the run, in order, before anything else; none may
// wait. A build of traps has none.
void DPRunLaunchCases(void);
// Every DP_CASE of the run (every DP_TRAP_CASE in a build of traps), one at a
// time on the main thread, then {"done": N} and the log line "devprobe: done
// N", N being the lines of cases the file holds; then done().
void DPRunCases(void (^done)(NSUInteger lines));
