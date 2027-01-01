# Threads

## Threads now

Each guest thread is run by an interpreter of its own on a host
thread of its own, from start to finish. The one lock that used to cover
everything is now two things, because "one host thread is inside bridge
state" and "one host thread is running a callback's guest code" turned out
to be different questions, and only the first has to hold while guest code is
merely being interpreted:

- **The bridge lock** covers the bridge's state: the handle table, the guest
  heap and mmap arenas, Objective-C dispatch, the per-depth callback stack
  slices. It is let go for the length of a guest run, and for the length of a
  host call the guest makes, so nobody holding it is ever waiting on a
  framework.
- **The turn** is which host thread is running a native-to-guest callback. A
  callback's run is cut into slices, and at each boundary the turn is offered
  to whoever is waiting for it -- at most every 4 ms, or every 0.5 ms while a
  thread is actually blocked on it. A slice is a count of steps, which says
  nothing of time to a run whose every call is the host's work, such as one
  that has shaders compiled: with a waiter blocked, the turn is offered at the
  first call that ends 4 ms after the last offer too, which
  `m32run --slowcalls` drives. A framework that calls in on a thread of
  its own waits two seconds for the turn before the callback is declined.
  The main context does not offer from inside a guest mutex to a waiter with
  no context of its own, because that waiter runs as the main context and
  would walk into the mutex. A context with an identity and a host thread of
  its own does: nothing waiting reads as it, and a device's main thread runs
  whatever mutex a worker holds.

Two kinds of callback wait a minute for the turn instead of two seconds,
because the framework sends each once and a guest that misses it is not late
but waiting for something that has already happened: a delivery made once
(a connection's bytes, the application's lifecycle), and the body of a thread
the guest started. A body is known in two ways. A send that starts a thread
on a method names its selector -- `detachNewThreadSelector:`,
`initWithTarget:selector:object:`, `performSelectorInBackground:`,
`performSelector:onThread:`. And a guest class that descends from NSThread or
NSOperation and overrides `-main` names nothing: it sends `-start`, or hands
the operation to a queue, and Foundation sends `-main` (for an operation
`-start`, where the guest overrides that) on a thread it made for the
object. That one is recognised as it arrives, by the receiver's class and
the thread it arrives on. Either way the body takes a guest context of its
own before it waits, so a main context spinning inside a guest mutex lends it
the turn, and its waits for a guest mutex have no bound, as a hosted
thread's have none. The state a queue reads of a guest's operation from its
own threads -- `-isFinished`, `-isExecuting`, `-isReady`, `-isCancelled`,
`-isConcurrent`, `-isAsynchronous` -- waits the same minute and takes its
context early too, but is a callback and not a body: declined, `-isFinished`
reads NO, and the queue never lets the operation go.
`IOS32_OWN_THREAD_MAIN=0` puts the two seconds back for both;
`m32run --ownmain` drives it.

A perform the guest queued for the main thread waits the minute as well. The
selector a guest names in `performSelector:withObject:afterDelay:` (with or
without `inModes:`) or `performSelectorOnMainThread:` is recorded
(`noteOncePerform`), and a callback of that name arriving on the main thread
is a delivery made once: the run loop sends it once, and a launch that asks
for the rest of itself that way, or a loop that re-arms itself from inside
the method, has ended for good if it is dropped. On any other thread the
name is a callback like the rest. The name is all the trampoline has, so a
timer on the same selector waits with it; and the wait is bounded twice: by
the minute, and by the first perform that waits a whole minute and is
declined -- from then the names wait two seconds like any callback, until
the main thread next has the turn. `IOS32_ONCE_PERFORM_WAITS=0` records
none; `m32run --onceperform` drives it.

A perform is asked for on the thread that asks, whoever is to do it. What a
guest's thread sends to a view or a view controller is made on the main
thread, at the next place the main thread can be stopped at; but a perform
that a run loop or a new thread is to take, and the taking back of one
(`aRunLoopIsToTakeIt`), touches nothing of UIKit's and is not such a send.
Made on the main thread, one that waits was done there and then, in the
middle of whatever the main thread was doing. A game's thread asks its GL
view for each frame so, the view draws under a lock, and the main thread,
laying that view out under the same lock, waited for itself for good.

The contexts callbacks take come out of a pool of eight
(`kMaxAdoptedContexts`), kept apart from the sixty-four slots of the guest's
own threads so that neither starves the other. A callback that finds all
eight live goes without, and runs as the main context for the length of its
entry. A thread's body that finds them live does not: the guest started it,
and on a device it has a `pthread_self` no other thread has, so it is given
a slot out of the guest's threads' room instead and counted against their
bound until it returns (`GuestThread::of_guest_room`) -- except the last
eight of that room (`kThreadBodyReserve`), which are `pthread_create`'s
alone. Running as the main context, the ninth of nine loader threads ended
with `[EAGLContext setCurrentContext:nil]` and the main thread drew with no
context from then on. The progress report counts them ("N of them thread
bodies in a slot of the guest's threads'"), and `m32run --gmutex` drives a
ninth entry of each kind.

A slot of either kind has two names, and they are the same number until
they cannot be. Its **Mach port** is the slot's for the session
(`GuestThread::port`): `pthread_mach_thread_np`, `mach_thread_self`,
`thread_suspend`, `thread_resume`, `thread_get_state`, `thread_info`,
`task_threads` and a thread's exception port go by it, and it names a
context with a stack whoever is in the slot, which is what a collector that
kept it needs. Its **pthread_t** is the thread's (`GuestThread::identity`):
`pthread_self`, `pthread_equal`, `pthread_join`, `pthread_detach`, the
scheduling calls, the thread's keys and a mutex's owner go by that. A
recycled slot's next thread has the last one's pthread_t unless the last
one ended joinable and unjoined; then that thread keeps it until it is
joined or detached, as on a device, its exit value is kept with it
(`ended_unjoined_`, at most 1024, the oldest forgotten past that), and the
next thread is given another. `pthread_join` of a thread that ended is
answered from there at once, whatever is in its slot now. `m32run
--dispatch` drives it.

What a pthread_t names is asked in one place (`threadNamed`): a thread that
runs, one that ended and is owed its join, or none. `pthread_kill` with 0 is how
a guest asks whether its worker still runs, and is 0 of the first alone;
`pthread_join`, `pthread_detach` and `pthread_cancel` refuse in an iPhone 5's
words. A signal other than 0 that a thread sends itself is raised as `raise` raises
it (see "A signal the guest sends itself"); one for another thread is accepted and
not delivered, and the log says so.

`pthread_cancel` marks the thread (`GuestThread::cancel_asked`), which ends
itself in the next cancellation point it calls or is parked in
(`dispatchCancellationPoint`; the names are in `cancellationPoint`). A wait on a
condition comes back first, with its mutex, and a wait for a descriptor is cut
short (`waitIsCutShort`). It ends as `pthread_exit` ends one: the handlers
`pthread_cleanup_push` hung on its pthread_t run, then its keys' destructors, and
its joiner is handed `PTHREAD_CANCELED`. A thread that computes goes on until such
a call even where its type is asynchronous, as on the phone. `m32run --threadends`
drives it.

A UI send a guest thread makes is remade on the main thread
(`runOnMainThread`): given to the main run loop (`giveToMainLoop`), listed, and
waited for with the turn and the bridge lent. The run loop is turned only when
the main thread is back in it, so every wait the main context makes on the
guest runs the list itself -- a condition wait, a wait for a real-time
thread, an `NSLock`, `NSConditionLock` or `NSCondition`,
`-waitUntilFinished`, a perform it waits for, a libc sleep (see below), and,
since two guests whose loaders draw with a mutex held
and one whose launch polls in a sleep, the wait for a guest mutex a thread of
the guest's holds (in hundredths of a second, with the report still once a
second) and `+[NSThread sleepForTimeInterval:]` and `+sleepUntilDate:`. A
send nobody takes is made on the thread that sent it after ten seconds, and
UIKit promises nothing about one made there. The mutex wait publishes the
main context as standing still, for a collector that stops the world; it
takes that back for the length of a send, waiting out any stop first.
`IOS32_MUTEX_WAIT_HOPS=0` and
`IOS32_MAIN_SLEEP_HOPS=0` take the two new ones away; `m32run --mainhops`
drives them.

A libc sleep on the main context -- `usleep`, `nanosleep`, `sleep`,
`mach_wait_until`, `this_thread::sleep_for` -- used to return at once and
pump, whatever it asked for. Under the cooperative scheduler that was the only
answer there was, since the pump was what ran every other thread. With host
threads it made a main thread that waits
for a worker a millisecond at a time into a spin on a core: a quarter of a
million turns a second in one engine's wait for its loader. So a sleep of a
millisecond or more is waited out (`waitOutMainSleep`): in passes of a
millisecond with the turn and the bridge lent, the pump turned between them
at the rate the spin turned it, a stop asked of the main context honoured,
and ended early by a UI send listed for the main thread -- which is made, and
the sleep comes back short, as one interrupted by a signal does. A block for
the main queue does not end it: on a device the main thread sleeps on, and the
block waits for its run loop. A sleep under a millisecond is a yield, as it
is on a worker; a sleep made from inside the pump is answered at once. A block
of the main queue is not inside it: `pumpThreads` runs those the loop is owed
once it is over, outside its latch, so that a sleep, a wait and an offer of the
turn in one are what they are in any callback.
`IOS32_MAIN_SLEEPS=0` is the sleep that returns at once; `m32run --mainsleep`
drives it.

The turn is given back by the thread that took it, and taken from it in one
case only: the thread is no longer in the process. A thread that ends inside a
guest call without unwinding gives the turn back from a thread-specific
destructor, and one that ends without running even that is found by the stall
watch, which asks the kernel's list of threads (`reclaimTurnFromGoneThread`).
The watch does not take the turn from a thread that exists, however long it
has held it and whatever the counts say: that thread still believes the turn
is its own, so taking it puts two host threads in the guest. It used to, on a
twenty-second clock, and took one from a main thread that was going round a
loop of message sends.

Every native-to-guest call runs on a stack slice of its own, claimed from a
pool of sixty-four for the length of the call (`claimCallSlot`). The lowest
eight are the main thread's alone (`kMainReserve`), so that other threads'
calls cannot leave it without one. A call from another thread that finds no
slice, and is not nested in a call that thread is already making, waits for
one to be given back -- with the turn and the bridge lent, because the calls
holding the slices are parked with the turn lent and need it to return -- for
a minute at most (`waitForCallSlot`); `m32run --callslices` drives both. A
nested call that finds none, and the main thread with its reserve used up,
are still refused as "guest re-entry too deep".

A pump -- `pumpThreads`, or the audio pump that runs the guest's queue and
render callbacks -- is marked twice: a latch for the process, which keeps a
second pump from starting on any thread, and a count on the thread that runs
it. The offer refuses on the count and not on the latch. A thread inside a
pump still has the turn unless it lent it, and what lends it there is a call
the pump's own work made: `AudioQueueStop` from a queue callback, a send that
waits for another thread from a queued block -- or the audio pump itself,
which lends it while it waits for the threads a render callback woke to
answer before it asks the next slice (`settleBeforeSlice`, see
[audio.md](audio.md#leaving-the-pump-to-wait-was-one-slice-a-frame)). That thread is then waiting to
take the turn back, and the thread that took it is the one that has to give
it -- a game loop that is the body of a thread of its own gives it nowhere but
at the offer. Refused on the latch, it kept the turn for good and the main
thread never left its pump. `IOS32_PUMP_HERE=0` puts the latch back into the
offer's test; `m32run --pumplend` drives it. A turn lent from inside a pump
that has not come back in five seconds is said in the log, with how many
offers were refused as mid-pump meanwhile.

The offer is also refused while the thread answers a question Foundation asks
with a lock of its own held (`askedUnderALock`, `KeepsTheTurn`):
`+automaticallyNotifiesObserversForKey:`, `+keyPathsForValuesAffectingValueForKey:`
and the forms of both that have the key in their names,
`+accessInstanceVariablesDirectly`, `-observationInfo` and its setter, and
`+resolveInstanceMethod:`. Measured on iOS 27.3 and macOS 26: while any of these
is answered, another thread's observation waits. Lent in the middle of one, the
turn went to a thread whose next step wanted that lock, a
`-willChangeValueForKey:` or the making of an operation; that thread waited with
the turn in its hand, the one with the lock waited for the turn, and the app
stayed at its launch image. An accessor and the observer's own method are asked
with nothing held and lend the turn as any callback does. So does a guest's
method that itself waits, for a mutex or a semaphore: there somebody else has
to run.

A C function the guest imports that waits for another thread before it
returns is answered the way a send that waits is, and which functions those
are is said by family and not one at a time. A generated forward reads the
guest's words and writes its answer inside the bridge's section. For a
function whose name begins with one of the prefixes in `OUTSIDE` in
`tools/generate_bridges.py` -- a stream's, a socket's, a host's, a net service's
-- it makes the SDK call outside the section (`gen::detail::callOutside`),
and with the turn lent as well, as a send `sendBlocksOutsideTheGuest` names
is made, unless the call makes the object, names its type or is one of the
few in `AT_ONCE` that read a word of it. These families share locks with
threads the framework runs for itself: a write waits for its connection to
open or for room, and a close takes the socket off its run loop and waits
for the lock the socket manager's thread holds, with the stream's own mutex
held against the connection queue. A function outside the families that
waits is listed in `WAITS`.
The arguments are the frame's own by then, and the slots and copied pointees
are written back once the section is held again, after asking again whether
the guest still has the memory. The read side of a stream, the hosts and the
net services are written by hand in `cg_bridge/network.mm` and make every
framework call the same way, through `callOutsideTheBridge`, with what they
read of the guest's registers read before it. A framework thread that calls
into the guest waits for the section without a bound, so a call made holding
it that waits on such a thread is a deadlock and not a delay: the threads
that open a connection call framework methods a guest may have replaced.
Every other generated call is made inside the section, because leaving it
costs a round trip on the mutex, 30 to 70 ns on a forward of 110 to 130; a
family that turns out to share a lock belongs in the prefixes.
`IOS32_GEN_SECTION=1` makes all of them inside as well; `m32run --streamwait`
drives a write that waits for its reader and `m32run --streamfamily` every
other call of a stream and a socket's invalidation, each stopped as at a
lock. A wait for the section that does not end is said once a second, with
the thread that holds it and the last import trap, which for a holder that
came in by a trap is the call it is inside.

A framework method the guest displaced is sent under an alias when the guest
calls through to the original, and the alias is classified as the selector it
stands for: a perform that waits for another thread lends the turn under
either name. `IOS32_ALIAS_BLOCKS=0` reads the alias's own name again;
`m32run --aliasblocks` drives it.

A managed object context and a persistent store coordinator are locks as well
as what else they are, and `-lock` sent to one waits with the turn lent, as it
does sent to an `NSLock`: the holder may be a thread that lent the turn inside
a fetch and is queued to get it back. `IOS32_CONTEXT_LOCK=0` keeps the turn
across it again; `m32run --lockblocks` drives it.

Work a send hands to other threads and waits for lends the turn as well,
because those threads need it: `-[NSOperationQueue
addOperations:waitUntilFinished:]` asked to wait, and an enumeration or a sort
of a collection asked to be concurrent. The flag decides, not the name. On the
main thread the operations are added without the wait and then waited for in
passes, with the sends other threads have handed the main thread run between
them, as for `-waitUntilFinished`. `m32run --lockblocks` asks each, with its
flag up and down.

What the turn is held for is a name the stall report prints, and it is the
holder's: a loan takes it off the record, and the regain puts back the name
the lender had. A turn that has an owner and no name is said to be held by an
unnamed call, not to be free.

What the watch calls a guest -- "looping" or "blocked, not looping" -- is read
from the steps it ran *and* the import traps it took. Steps are added up where
a slice or a call ends, and a loop that traps every few instructions ends
neither. The traps are the main context's own, since the line is about a main
thread that has not come back to its run loop: a thread of the guest's that
polls beside a main thread standing in a framework's wait takes traps by the
million, and that is not the main thread looping. The line gives both
counts. `m32run --turnwatch` drives both decisions.

Guest mutexes really exclude, and ownership is by guest context rather than by
host thread. `IOS32_GUEST_MUTEX=0` puts the old no-op back, as the arm a
contention test has to see lose (`m32run --gmutex`).

A thread the guest did not make has an NSThread the guest did not make: the
main thread's, and that of any thread a framework started. A guest with a
thread class of its own reads that class's ivars off whatever
`+[NSThread currentThread]` answers -- one engine keeps each thread's context
there, the main thread's included -- and on a device the word lands in the
slack of the object's allocation, a 52-byte NSThread in a 64-byte block. A
handle has only the next handle's word behind it. So for a guest that has a
thread class with ivars of its own, such an object is a shell in the guest's
memory instead: the host's object still, to every send, with zeroed room for
the guest's largest thread class. A guest with no such class is given the
handle it always was. `IOS32_THREAD_SHELL=0` puts the handle back;
`m32run --threadshell` drives it.

A condition wait on a guest thread can come back without having slept, in
one case: a signal sent while the wait's trap was waiting to be let into the
bridge. It is answered as a spurious wakeup with the mutex never let go of. A
signal that finds nobody registered on its condition is otherwise lost, as on
a device, and nothing is kept for a waiter that arrives later: a mark on the
condition cannot tell the wait the signal was meant for from the next one the
thread makes. A parked waiter listens for signals to its own condition, or to
one of the few that share a cell of a small table with it, rather than to
every signal in the process.

A park is a wait of one 2 ms slice that the thing waited for may end early,
and each kind of wait listens for its own: a sleep for the clock alone, a
condition wait for its signal, a wait on a semaphore (Mach, POSIX or
dispatch) for a post to it, and a wait for a mutex -- a lock that found it
held, or a signalled condition wait wanting its mutex back -- for a guest
mutex being let go of. A release wakes the parked threads only while a park
of that last kind is under way, and a post wakes a thread parked on a
semaphore at once, where it used to be found at the end of the slice. The
slice bounds whatever is missed. `IOS32_PARK_WAKE=0` is the old wake, in
which every release ended every park that was not a sleep or a condition
wait; `m32run --hthreads` drives both.

Scheduling is kept, and for a guest linked before iPhone OS 4.3 it is
honoured where a guest could have depended on it. Every device before the
iPad 2 had one core, and on one core a thread made SCHED_FIFO or SCHED_RR
above the thread that wakes it ran the moment it was runnable and until it
blocked; code written there has waits with no predicate and signals with no
mutex, and was right. So `pthread_setschedparam`, and the policy and priority
of the attribute a thread is made with, are recorded and answered back, and a
context stands aside for a real-time thread above it at three points:

- having raised a thread above itself with `pthread_setschedparam`, or made
  one there with an attribute that says so explicitly, it waits until that
  thread first reaches a wait (a condition, a mutex, a sleep, a semaphore, a
  Mach receive, a join) or ends;
- about to signal or broadcast a condition, it waits for a thread that last
  slept on that same condition and is running -- on its way back to it -- so
  the signal finds it registered;
- having signalled or broadcast a condition such a thread is registered on,
  it waits until the thread is in a wait again or has ended.

And at no others, on purpose. Some five hundred apps in the corpus set a
real-time priority, mostly on mixers and workers that run beside the main
thread and always did; waiting for every running real-time thread would
serialise them. So a running thread that last slept on another condition, or
on none, is not waited for, and an unlock is not a hand-over point: who gets
a mutex first is not something its waiters could have relied on, and the
uncontended unlock stays the single compare-and-swap it was.

The wait is a sleep with the turn and the bridge lent; the main context goes
on running workers' UI sends and honouring a stop asked of it, as it does in
its own condition wait. It is capped at 20 ms, and a thread that runs the cap out
three times without once being seen in a wait is not waited for again until
it has slept -- said once in the log. A callback on a thread a framework lent
does not wait at all. The counts are said at the end of a session and with a
stall, as "real-time threads: N hand-overs to one just woken, N waits for one
still running, N of them out of time". `IOS32_RT_HANDOFF=0` turns it off and
`=1` turns it on whatever the link date; `m32run --rtsched` drives it, holding
each thread it makes short of its first instruction until the bridge stands
aside for it or the probe lets it go (`holdThreadStartsForProbe`, which nothing
in the app turns on) -- the moment one core had not yet reached a thread just
made, which a host thread of its own otherwise passes in microseconds.

The main thread's own priority is honoured at one more point. UIKit gives it 47,
and a thread `NSThread` makes has 31. On an iPhone 5 with one core left to the two
of them, a thread just started did not run while the main thread worked: not for 43
to 365 ms, by when the work had brought the main thread's priority down, and at
the first moment the main thread slept, for a millisecond or in its run loop
(`tools/devprobe/cases/fw_thread_start.m`). A game leans on it without a word: it
starts the thread it draws from in `-applicationDidBecomeActive:` and draws from its
view's first `-layoutSubviews` as well, so side by side both made its textures and
took the first step of its loading, which then never ended.

So the first body of the guest's on such a thread waits, holding nothing, until the
main thread stops for something (`startBehindMain`): its run loop about to sleep,
after the commit that lays out and draws, or a wait of the guest's own. A wait of a
framework's is not seen, and a main thread may never stop, so after a quarter of a
second the thread begins beside it, as it did there. Any other then begins at once until
the main thread has stopped again and a second has gone by, or a loader that reads each
file on a thread of its own, the main thread spinning the while, would wait at every
file. One given the main thread's priority or more begins at once. A block for a
global queue waited there and does not here.

A thread of `pthread_create`'s waits as well, ahead of its first instruction, and no
longer once it is given that priority. On the iPhone 5 it ran at once, though its base
priority read 31 too. That answer is not followed. A game of iPhone OS 3 makes such a
thread in `-applicationDidFinishLaunching:` and sets up in
`-applicationDidBecomeActive:` what the thread sets up too; side by side each read what
the other had not made yet, and the game faulted or stayed at its first picture, so the
system it was made for cannot have run the two together. There was no device of that
time to measure on.

Only what the main thread starts waits for it. On one core no other thread runs while the
main thread works, so none starts another then; and one that a thread did start was
running on that iPhone 5 before its maker had gone on, whether the maker then worked or
slept (`tools/devprobe/cases/fw_thread_pair.m`). Here the maker runs beside a main thread at
work, and what it starts begins at once. Held for the main thread it was late: a game's
drawing thread starts one for the network where none has said that it runs, looked again a
frame later, started a second, and now and then one of the two died of what both wrote and
the game stayed black. A thread of `pthread_create`'s knows who made it. A send that starts
one -- `-start`, a detached selector, a perform in the background, an operation for a queue
-- is noted as a thread of the guest's makes it, with the object whose method the body is,
and the body that comes for that object waits for nothing (`noteAStartByAThread`).

Two that the main thread starts in a row both begin as it stops. On that phone the second
began as the first slept or had ended, or 10 ms and more into its work. That order is not
followed: nothing has been seen to need it.

The log says of the first few how long each waited and why it went on.
`IOS32_STARTS_BEHIND_MAIN=0` turns it off and `=1` turns it on whatever the link
date; `m32run --startsbehind` drives it.

The details, with the measurements behind each constant, are in the comments
of `core/include/ios32/objc_bridge.h` (`takeGuestTurn`, `enterBridge`,
`leaveBridgeForGuestRun`, `leaveBridgeForHostCall`, `hostedThreadMain`).

### Answers that keep a second thread out

Four answers were written for the cooperative scheduler, under which two guest
threads were never inside one section, and let a second thread in once each
had a host thread of its own. They are the ObjC bridge's now, because keeping a
thread out needs to know which context is asking and to wait without holding
the bridge:

- `flockfile`, `funlockfile` and `ftrylockfile` are the guest mutex keyed by
  the stream's handle (`kCxxSync`, as libc++'s `std::mutex` already was). Once
  the guest has locked a stream, every stdio call that names one takes that
  lock for its length, ahead of the bridge's section (`takeStreamLock`), so a
  plain `fputs` waits for a holder's `funlockfile`. Until then a stdio call
  costs one relaxed load more.
- libc++'s `__sp_mut::lock` and `unlock`, which shared_ptr's atomic functions
  take, are the guest mutex keyed by the one cell `__get_sp_mut` hands out.
- `std::call_once` is `dispatch_once_f` under another name: same registers,
  same done value, and latecomers wait until the function has run.
- A function-local static's guard is answered beside `dispatch_once` with the
  same wait (`waitForOnceRunner`): one runner, a guest thread that arrives
  meanwhile tries its trap again, the main context waits where it is (ten
  seconds at most), and an abort hands the guard to a waiter.
- `@synchronized` (`objc_sync_enter`, `objc_sync_exit`) is a recursive guest
  mutex lent to the object's word while anybody is inside or waiting
  (`lendObjectLock`), as the runtime's own list lends its locks. Leaving a
  section one is not in answers -1, and nil goes in and out with 0. Both were
  answered with nothing, and nothing in a log said so: what showed was an
  array one thread emptied while another walked it.
- An atomic C++ property's copy (`objc_copyCppObjectAtomic`) runs its helper
  under one guest mutex, and an atomic object property's getter answers a
  reference the caller's pool holds, so that a setter on another thread cannot
  free it on its way to the caller.

`m32run --oneatatime` asks each with a second context on a host thread of its
own; `IOS32_GUEST_MUTEX=0` is the arm in which the stream, the shared_ptr
mutex, `@synchronized` and the copy let it in.

Three more of the same age were found then and answered later:

- `<future>`'s set (`set_value`, `set_exception`, a promise's end) takes the
  shared state's mutex around setting the ready bit and broadcasting, as
  libc++'s does (`dispatchCxxFuture`). These forms are answered ahead of the
  section, so without it a setter could land between a waiter's look at the
  bit and its condition wait, and the waiter slept through the broadcast until
  its park's cap (2 ms; half a second on the main context). A setter that has
  to wait for the mutex changes nothing until it is let in, and a waiter that
  was woken finishes its wait, taking the mutex back, before it looks again.
- `dispatch_block_wait` waits until the block has run wherever it was put --
  the FIFO, a thread of its own, `callGuestBlock` on another context, a
  group's notify (`blockStillOwed`) -- and times out at its deadline. A guest
  thread is put back to try again, as at a semaphore; the main context waits
  where it is (`waitOnMain`, below). A block never submitted is done at once,
  because one the guest called itself reaches no trap and cannot be told from
  it.
- `pthread_setname_np` names the calling thread and `pthread_getname_np`
  reads the name of the thread its pthread_t names, kept per context in the
  ObjC bridge (`setThreadName`, `threadName`); a hosted thread's host thread
  is given the name too.

`m32run --setwaitname` asks each of them the same way, and holds a waiter
between its look and its wait (`holdFutureWaitForProbe`, set by that probe
alone) for a setter to be kept out of.

### libc++'s calls that are several

`<future>`'s calls, `std::timed_mutex`, `std::recursive_timed_mutex`,
`std::shared_timed_mutex` and what a `std::thread` puts off to its end are each
several pthread calls in a row (`cxx_threads.mm`), answered ahead of the
bridge's section as `std::mutex` is. Any of those calls may have to wait. The
whole call then goes back as it came (`CxxSteps`), and `future_phase_` says
which of its waits it was in when it is made again, so that no part of it
happens twice.

The app's own code works on the same words, since the timed halves of the
mutexes and every state with a value are templates compiled into it. So the
layouts are libc++'s, a state is marked only with its mutex held, and owners
are counted atomically, those of `shared_ptr` too.

- A deferred function is run by the first thread that waits for it, with the
  state's mutex let go of.
- A state that ends with an exception has no value to destroy, and a promise
  that ends unkept stores `broken_promise` for a future that still asks. What
  libc++ refuses -- a second future, a second value, a promise with no state --
  is refused with its `std::future_error`.
- What is put off to a thread's end (`set_value_at_thread_exit`,
  `notify_all_at_thread_exit`) is kept in the record `std::thread` files under
  libc++'s thread key, whose destructor does it, in the order it came. On a
  thread `std::thread` did not start there is no record: libc++ reads through
  the null pointer there, and this does it at once.
- An exception thrown again out of an `exception_ptr` has a header of its own
  (`kCxaPrimary`), as the C++ runtime's dependent exceptions have. Two threads
  can be in handlers of one object, and the object lives until the last of
  them has left, whatever held it before.

`check_the_cxx_librarys_threads_answer_as_the_macs_own_do` builds one program
for the Mac, over the system's own libc++, and for a guest, and holds the
guest to the Mac's answers.

### A wait on the main context lasts until the work is done

A guest thread that has to wait is put back on its trap and parked. The main
context waits inside the call, in one place for all of them (`waitOnMain`):
`dispatch_group_wait`, `dispatch_block_wait`, a dispatch, a Mach and a POSIX
semaphore, `dispatch_once` and a static's guard. Between two looks at what it
waits for it runs what only it can -- the sends the guest's other threads
have made on the main thread, which may stand between one of them and the very
post waited for, the pump, and the stop a collector asked of it. Not the main
queue's blocks: a device's main thread runs none while it waits either.

It ends when the work is done or the guest's own deadline has passed. A wait
with no deadline ends after ten seconds (`kMainWaitGiveUp`) with a line in the
log, `main has waited 10 s for ...`, where a device would wait for ever: what
it holds up is the launcher too. The bounds used to be a quarter of a second,
fifty milliseconds and four thousand looks, from when the guest's threads ran
only inside these loops, and a main thread that waited for a second's work on
another thread went on and used what was not there yet.

`dispatch_group_wait` did not wait at all: it drained the FIFO and answered
"timed out" for a group whose block was out on a thread of its own. And a
group counts what is submitted to it (`QueuedBlock::group`, `QueueOut::group`):
its blocks were looked up by address, so that one submitted twice left once
and the group was never empty again.

`m32run --mainwaits` makes each of these waits from the main context and from
a thread while another thread needs 600 ms.

### A suspended queue starts nothing

`dispatch_suspend` is counted per queue (`queue_suspends_`), a source from its
create at one and an inactive queue until its activation, and a queue holds
back every block it has not started while it, or any queue up its target
chain, has a count (`queueSuspended`): an async or barrier block, a
`dispatch_after` whose time has come, a group's block and so the group's
notify, a source's handler, and a `dispatch_sync`, which waits for the resume
for as long as it takes, as a device does. A
block already running goes on to its end. The resume that takes the count to
nothing puts the held blocks out at once (`queueResumed`), in the order they
came. A source cancelled while it is suspended runs its cancel handler only
once it is resumed, and its event handler never. The main queue and the
global queues are neither suspended nor resumed: libdispatch returns from
both calls at once for its global objects. A resume of a queue that is not
suspended is libdispatch's crash and is said here and ignored.

A `dispatch_sync` waits wherever it is made, a block the main thread's drain
is running included (`runQueue`), and holds no latch of the drain's while it
waits, so a worker's wait leaves the main queue running. The main thread's
own wait runs no block of the main queue, whose thread is blocked in the sync
on a device (`main_sync_waits_`), but does what a worker or a thread of the
pool would meanwhile, since the resume or the block it waits for may be
theirs: it makes the UI sends workers hop to it (`runPendingMainHops`),
hands out the blocks owed a thread (its reap), and runs the blocks of other
queues that the FIFO keeps for the main thread's drain -- a timer's, a
descriptor source's or a registration handler on a global or a guest queue,
and a data source's on a global queue -- which a drain the sync is inside
cannot reach (`runPoolBlocksFromMainWait`).

A wait for a resume has no bound (`waitForQueueBlockOut`): a device waits
for the resume however long it takes, and for good if none comes. What ends
it here is the session's end at any step of its teardown -- `shut_down_`, a
guest that has died, the hosted threads being stopped (`stop_threads_`), a
goodbye whose budget is spent -- so that a stop always reaches the guest's
threads and the launcher's own goodbye always ends. It is said once in the
log when it has waited five seconds, and again when the resume lets it go,
so that a guest hung on a resume is visible in a crawl's log. The five
seconds a `dispatch_sync` gives a block out on another thread before it goes
on without it stay, as a guard against a block that never ends through a
fault of this side's; that clock runs only while nothing holds the queue.
Past the five seconds the main thread's wait yields a millisecond a pass, as
its sleep does, rather than a quarter of one. Until 2026-12-17 the resume had
the same five seconds, and the sync block then ran ahead of the blocks the
suspend held.

Until 2026-12-16 a block given to a serial queue of the guest's went out to a
thread whatever its count said, and only the drains asked, so it ran before
the resume; and a `dispatch_sync` made from a main-queue block returned at
once, ahead of the queue's blocks and of the resume. `m32run --suspend` asks each of these through the guest's
imports, with blocks of guest code that number themselves from one count the
probe numbers its resumes from; `tools/devprobe/cases/dispatch.m` asks a
device the same.

### The main queue is served at the main thread's run loop

A device's main thread comes to its main queue between the callouts of its run
loop and nowhere else. So each block the guest gives its main queue, or a queue
aimed at it, takes one place on the host's (`askMainQueue`), and the place runs
the oldest block that is due (`serveMainQueue`). The host's run loop serves it
as a device's does: after the callback that dispatched it and whatever the main
thread was called for, in its order among the operations of
`+[NSOperationQueue mainQueue]`, and inside a loop a framework turns. The
FIFO still holds the blocks, since a suspend, a `dispatch_sync` that goes
behind them and the session's end look there; and the pump, which runs at the
guest's traps, at the end of its callbacks and in the main thread's waits,
passes over them. What finds no place (a turn refused, a drain already
running) is left to the idle pump, which is at the run loop too.

The block is not run in the place itself. A guest turns the loop inside a block
or a perform until its dialogue is answered, and inside a block of the host's
main queue such a loop serves nothing of that queue: neither the dialogue's
presentation, where that is one of its blocks, nor the launcher, which shares
the queue with the guest and is a process of its own on no device. So a place
that is reached gives the run to a source of the main run loop
(`giveToMainLoop`), as a worker's UI send does. An operation of the guest's
that the host's queue has behind it in the same pass would then overtake the
block, so a guest's block or an operation's `-main` or `-start`, called by the
loop, first has the places already reached answered (`answerMainQueueFirst`).
Only those: a framework can ask a guest's object about itself with a lock of
its own held, and no block may run there. An `NSInvocationOperation`'s method
is not told from any other and can still overtake.

A loop the guest turns inside a block of the main queue does not serve the
guest's main queue, here as on a device. Where the guest's launch was itself begun from a
block of the host's main queue, that queue serves nobody until the launch is
over, so a loop the guest turns runs the blocks itself
(`drainMainQueueInTurn`).

Until 2026-12-28 the pump ran them. One dispatched from the launch callback ran
before `UIApplicationDidFinishLaunchingNotification` and
`-applicationDidBecomeActive:`; an iPhone 5 on iOS 9 ran it after both, after
the first layout and after the timers that were due
(`tools/devprobe/cases/fw_launch_order.m`). `m32run --mainqueue` asks where one
runs.

### A dispatch_after goes to its queue when its time comes

libdispatch makes a `dispatch_after` a timer that, when it fires, gives the
block to its queue as `dispatch_async` gives one. So does this side for every
queue but the main one (`queueAfter`): the block waits on the FIFO timed
(`QueuedBlock::timed`), which no drain runs and no thread is handed, and when
its time comes `startTimedBlocks` gives it to its queue through
`startAsyncBlock`, earliest time first -- to a thread of its own for a serial
queue of the guest's or a global queue, behind whatever that queue was given
before the moment, held while the queue or a queue up its target chain is
suspended, and to the main thread's drain for a queue aimed at the main
queue. That is asked at every reap, `dispatch_async` and `dispatch_sync`, so
a block given after a `dispatch_after`'s time has come goes behind it even
when no pump has come between. A time already come, `DISPATCH_TIME_NOW`
above all, is a `dispatch_async` at once. The main queue's `dispatch_after`
waits on the FIFO as it did, and takes its place on the host's main queue when
it is due.

A block that runs on a thread of its own can do what any block of a global
or serial queue can: a UI send is remade on the main thread
(`runOnMainThread`, above), with the turn and the bridge lent; a
`dispatch_sync` onto the main queue is a hop; a wait parks the thread and
not the main one; a GL call finds the thread's own context, which is none
unless the block sets one, as on a device.

Until 2026-12-17 a `dispatch_after` waited on the FIFO where it was given,
for the main thread's drain to run once due, whatever its queue: a serial or
global queue's ran on the main thread, where a device runs it on a thread of
its pool, and a serial queue's ran ahead of a block given to the queue after
it and before its time. Source handlers on a guest or global queue still go
that way: a timer's, a descriptor source's and a registration handler. Each
of those is kept from being queued twice by a look at the FIFO alone, and
a timer at sixty a second would ask for sixty threads a second, so they are
not the same change. A data source's and those of the kernel's sources go to a
thread, on a guest queue and on a global one.

### What the kernel tells a dispatch source

A source of a file or a directory (VNODE), of a process (PROC), of a signal, of
memory running short and of a Mach port is made as an iPhone 5 with iOS 9 makes
it, and gets no source at all, a null, for a handle or a mask it refused
(`kMade` in `_dispatch_source_create`). Until 2026-12-30 each of them ended the app.

- A file's and a process's is a kqueue of its own (`SourceWatch`,
  `objc_bridge/kernel_sources.mm`), filled in at the first resume -- what was done
  to the file before that is not told -- and asked by the pump. The flags are the
  kernel's own, NOTE_WRITE and the rest, and what comes together arrives together.
  It is not a host dispatch source, because the libdispatch of today ends the
  process where a descriptor is closed under its source, and iOS 9's did not. A
  process there is not has ended, and its source is told that at once.
- A signal's counts the ones the guest sends itself. None comes from outside.
- Memory pressure is what the host's own source of that type says.
- A Mach port's hears nothing, since no port of a guest's carries a message.

A handler is never out twice: what comes while it runs is the next run's, all of it
together (`blockStillOwed`), so `dispatch_source_get_data` answers the same from a
handler's first line to its last. `m32run --kernelsources DIR` drives them, and
`tools/devprobe/cases/fw_dispatch_source.m` asked the device.

### A signal the guest sends itself

`raise`, `kill` of the app's own process and `pthread_kill` of the calling thread go
to the handler the guest set, which has run by the time the call returns, on that
thread (`raiseAtTheGuest`). It is entered below the caller's frame on the guest's own
stack, so it may leave by `siglongjmp`. A signal the guest ignores is over with the call, and so
is one that does nothing by itself -- SIGURG, SIGCONT, SIGCHLD, SIGIO, SIGWINCH,
SIGINFO. One raised inside its own handler waits until that has returned. Any other
ends the app, and the log names the signal; none reaches the host's process. So does
the signal of a fault raised again by the fault's own handler, which on a device goes
round for ever: the instruction faults again each time the handler returns.
`abort` ends the app whatever it has set for SIGABRT.

### A thread started again

An NSThread is started once. On the iPhone 5 (iOS 9) a second `-start` raises
NSInvalidArgumentException, "attempt to start the thread again", whether the
thread runs, was cancelled or has ended, and whatever SDK the app was built
against: 3.1, 4.3 and 9.0 were asked (`fw.thread.again.*` in tools/devprobe).
Today's Foundation raises too.

A game built against the 3.2 SDK sends `-cancel` to the thread of its loop as a
match is set up, which that loop never looks at, and `-start` as the match
begins. Nothing of the game's catches the exception, so on a system that raised
it no match could ever have begun: its own let the thread run on. For an app
linked before iOS 4.0 the send therefore comes back with nothing done while the
thread runs (`aRunningThreadMayBeStartedAgain`; `IOS32_THREAD_AGAIN=0` turns it
off). What the systems before iOS 4 did for a thread that had ended is not
known, and it raises.

## The cooperative scheduler

*This is how guest threads were first run. It was the other arm of a switch
(`IOS32_GUEST_THREADS=0`, and in Settings a cooperative choice beside the parallel one) long after host
threads became the default, kept so that a threading regression could be told
apart from everything else by switching arms -- bringing up the parallel arm
had exposed five defects that each looked like working code. Settings stopped
offering it on 2026-12-11, and the same day it was removed: nothing used it, it
had drifted from the parallel arm (no key destructors on a thread's way out, no
Mach suspend), and every wait somebody touched had to branch on it. The two
tests only it could run were rebuilt on host threads first: `m32run --rtsched`
holds a thread short of its first instruction instead, and `m32run --threads`
runs its thread on a host thread of its own.*

A guest thread was an interpreter of its own, advanced a bounded number of
steps whenever the running context gave way -- between frames, or at any
`usleep`, `sched_yield` or `pthread_cond_wait` -- by `pumpThreads`, which took
a bite of each thread in turn on whichever host thread was pumping. Exactly one
guest context was live at a time, so no lock was needed anywhere, and guest
mutexes were no-ops (that no-op is `IOS32_GUEST_MUTEX=0` today). Condition
variables were real: a waiting guest thread parked on a signal count and
re-entered the wait each slice until the count moved -- the park protocol
hosted threads still use.

`pumpThreads` keeps its name and the rest of its work: the dispatch sources,
the queued blocks, host work and camera frames, and the stall report.

## Elsewhere

- [Compiled threads](recompiler.md#compiled-threads-fuel-unwinding-and-the-idle-pump):
  fuel, unwinding, and the idle pump that ran the cooperative threads while
  the main thread would otherwise sleep.
- [A tick that arrived at 39 Hz](audio.md#a-tick-that-arrived-at-39-hz): what
  waiting for the turn costs a driver thread.
