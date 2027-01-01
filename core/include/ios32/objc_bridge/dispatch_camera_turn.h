// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: dispatch state, the C++ synchronisation aliases, the fake camera, the guest turn's counters and borrowed identity.
    static uint64_t dispatchNow();

    // A dispatch source, which here is a timer and nothing else.
    //
    // Only DISPATCH_SOURCE_TYPE_TIMER is answered; see _dispatch_source_create
    // for what happens to the other two the corpus asks for and why they are
    // refused rather than given a handle. A timer's whole behaviour is "run
    // this block on that queue every `interval`", so what it needs to be is a
    // due time and a block -- which is exactly a dispatch_after that puts
    // itself back. So it fires *onto the guest's own FIFO*, through
    // startAsyncBlock, rather than onto a host timer: the handler is guest
    // code, and guest code runs inside the turn and the bridge's section or it
    // runs against a guest nothing has locked.
    struct DispatchSource {
        uint32_t queue = 0;
        // Both handlers are heap copies made by blockCopyForGuest, because
        // they outlive the call that set them by definition.
        uint32_t handler = 0;
        uint32_t cancel_handler = 0;
        // Unix-epoch seconds, the clock dispatchNow makes and blockDue reads.
        double next_fire = 0.0;
        double interval = 0.0;  // 0 for a one-shot
        bool armed = false;     // dispatch_source_set_timer has been called
        bool cancelled = false;
        // Cancelled while suspended, its cancel handler not yet run: it runs
        // once the source is resumed. See pumpDispatchSources.
        bool cancel_owed = false;
        // A timer, or one of the three a guest feeds itself through
        // dispatch_source_merge_data. Those fire when something was merged,
        // not on a clock, and deliver what was merged. Or a descriptor's:
        // Read and Write fire while the descriptor is readable or writable,
        // which the pump asks it each turn. Or one the kernel feeds: a file's
        // changes, a process's end, a signal the guest sends itself, memory
        // running short. A Mach port's are made and hear nothing, since no
        // port of a guest's carries a message. See kernel_sources.mm.
        enum class Kind : uint8_t {
            Timer, DataAdd, DataOr, DataReplace, Read, Write,
            Vnode, Proc, Signal, Memory, MachSend, MachRecv
        };
        bool fedByTheKernel() const { return kind >= Kind::Vnode; }
        bool fedByTheGuest() const { return kind >= Kind::DataAdd && kind <= Kind::DataReplace; }
        Kind kind = Kind::Timer;
        uint32_t handle = 0, mask = 0;  // as dispatch_source_create had them
        // What dispatch_source_get_data answers inside the handler, and what
        // has been merged since it last ran.
        uint32_t data = 0;
        uint32_t pending = 0;
        bool merged = false;
        // Run once, the first time the source could deliver anything.
        uint32_t registration = 0;
        bool registered = false;
        // Resumed once, and so in the kernel's hands; what watches for it.
        bool installed = false;
        std::shared_ptr<struct SourceWatch> watch;
    };
    std::unordered_map<uint32_t, DispatchSource> dispatch_sources_;
    void installSource(DispatchSource& s);
    void installSourceNamed(uint32_t token);
    void askTheKernel(DispatchSource& s);
    // A call this side builds as a block literal, so that every queue can
    // carry it: a function and up to four words for r0-r3. The _f forms and
    // the dispatch_io handlers are these. See _dispatch_ios32_call.
    uint32_t dispatchCall(uint32_t fn, std::initializer_list<uint32_t> args);
    std::unordered_set<uint32_t> dispatch_calls_;
    // The same literal for a source's handler set by function
    // (dispatch_source_set_event_handler_f), against the source it is the
    // handler of. Apart from dispatch_calls_ for two reasons: a handler runs
    // every time its source fires, so the literal is not freed when it has run
    // once; and its one argument is the source's context as it stands at the
    // firing, not as it stood when the handler was set.
    std::unordered_map<uint32_t, uint32_t> dispatch_source_calls_;
    // dispatch_set_context's values, by object.
    std::unordered_map<uint32_t, uint32_t> dispatch_contexts_;
    // The attributes dispatch_queue_attr_make_initially_inactive made, each
    // with the one it was made from; and the queues made with one, which wait
    // for dispatch_activate.
    std::unordered_map<uint32_t, uint32_t> inactive_attrs_;
    std::unordered_set<uint32_t> inactive_queues_;
    // The sources dispatch_activate has been called on: born suspended once,
    // activated once.
    std::unordered_set<uint32_t> activated_sources_;
    // libc++'s mutexes, condition variables and threads, answered as the
    // pthread calls they are made of; see dispatchCxxSync. The alias for each
    // import index, looked up once; the pthread import each one goes to; and
    // the timespec a timed wait's deadline is handed over in, per variable.
    // The same table names the stream locks (flockfile and its two), the
    // mutex shared_ptr's atomic functions take, std::call_once, and the stdio
    // calls that lock their stream as they run.
    const void* cxxSyncAliasFor(uint32_t import_index);
    BridgeResult dispatchCxxSync(Interpreter& interpreter, const void* alias);
    // Whether an alias is a stdio call that locks its stream rather than one
    // answered as something else; see the head of dispatchBody.
    static bool isStreamCall(const void* alias);
    // A stdio call's stream, locked for the length of the call once anything
    // in the session has locked a stream itself: true with *held the stream
    // when it was taken (or 0 when the call names no stream of ours), false
    // with *out the answer when the lock left the call to be made again. See
    // the head of dispatchBody.
    bool takeStreamLock(Interpreter& interpreter, const void* alias, uint32_t* held,
                        BridgeResult* out);
    void dropStreamLock(Interpreter& interpreter, uint32_t stream);
    // Set the first time the guest locks a stream itself, and never cleared:
    // until then no stdio call takes its stream's lock, because nothing could
    // be holding one. One relaxed load, made only by a stdio call.
    std::atomic<bool> stream_locks_{false};
    // <future>'s calls and the timed mutexes', which are several pthread
    // calls in a row: see cxx_threads.mm. `future_phase_` is where each
    // thread is in the one it is part way through, because a call that
    // blocked comes back as itself.
    struct CxxSteps;
    BridgeResult dispatchCxxFuture(Interpreter& interpreter, const void* alias);
    BridgeResult dispatchCxxTimedMutex(Interpreter& interpreter, const void* alias);
    void atWaitersGap();
    void forgetCxxSteps(const Interpreter* interpreter);
    BridgeResult pthreadAs(Interpreter& interpreter, const char* name,
                           std::initializer_list<uint32_t> args, bool* finished);
    std::unordered_map<const Interpreter*, uint8_t> future_phase_;

public:
    // m32run --setwaitname's hold on a waiter between its look at a shared
    // state's ready bit and its condition wait: the next waiter to reach that
    // moment, on whichever context, runs `at_gap` there, holding the state's
    // mutex, and the hold is gone. It is the moment a setter on another host
    // thread has to be kept out of, which no probe can otherwise land in.
    // Nothing but that probe sets it.
    void holdFutureWaitForProbe(std::function<void()> at_gap) {
        std::lock_guard<std::mutex> held(cxx_sync_mutex_);
        future_gap_probe_ = std::move(at_gap);
        future_gap_armed_.store(true, std::memory_order_seq_cst);
    }

private:
    std::atomic<bool> future_gap_armed_{false};
    std::function<void()> future_gap_probe_;
    std::once_flag cxx_sync_once_;
    std::unique_ptr<std::atomic<uint8_t>[]> cxx_sync_;
    size_t cxx_sync_size_ = 0;
    std::mutex cxx_sync_mutex_;
    std::unordered_map<std::string, uint32_t> cxx_sync_targets_;
    // dispatch_data_t: a handle and one contiguous run of guest memory. The
    // real one may be a list of regions; one region is a list of one, and
    // everything a guest can ask of the API is answerable from it.
    struct DispatchData {
        uint32_t addr = 0, size = 0;
    };
    std::unordered_map<uint32_t, DispatchData> dispatch_data_;
    uint32_t makeDispatchData(uint32_t addr, uint32_t size);
    // DISPATCH_DATA_EMPTY's address, and the two destructor variables' -- the
    // guest passes the value it loads from those, which is the address.
    uint32_t data_empty_ = 0, data_destructor_free_ = 0, data_destructor_munmap_ = 0;
    // dispatch_io_t: a descriptor, read and written at the call and handed
    // back on the channel's queue.
    struct DispatchIO {
        int fd = -1;
        int error = 0;          // why the path did not open, for every handler
        uint32_t type = 0;      // DISPATCH_IO_STREAM 0, DISPATCH_IO_RANDOM 1
        uint32_t queue = 0, cleanup = 0;
        bool owns_fd = false;   // opened from a path, so closed with the channel
        bool closed = false;
    };
    std::unordered_map<uint32_t, DispatchIO> dispatch_io_;
    // Fires whatever is due, from the pump, just before the FIFO is drained so
    // that a handler queued now is run in the same turn.
    void pumpDispatchSources();
    // Whether any source could still fire, which is one of the questions the
    // pump asks before deciding a session has no guest work left to do.
    bool haveLiveSources() const;
    // The addresses bindDataSymbols gave the dispatch_source_type_s variables,
    // by address and spelled the way the header spells them. That address is
    // what a dispatch_source_type_t *is*: the header defines
    // DISPATCH_SOURCE_TYPE_TIMER as `&_dispatch_source_type_timer`, so the
    // guest passes the symbol's address and identity is the whole test. The
    // name is kept beside it so that dispatch_source_create can refuse a type
    // it does not answer by saying which one it was.
    std::map<uint32_t, const char*> source_types_;
    // The timer's own, which is the one type that is answered rather than
    // named, so it is compared against on every create.
    uint32_t source_type_timer_ = 0;
    // What asl_open and asl_new answer: one small block of the guest heap,
    // made on first use. A client and a message are opaque, nothing reads
    // either, and NULL is the failure; see the ASL arm.
    uint32_t asl_handle_ = 0;
    // Values the guest attached to a queue with dispatch_queue_set_specific,
    // by queue and then by key. Both are opaque guest words.
    std::map<uint32_t, std::map<uint32_t, uint32_t>> queue_specifics_;
    // What dispatch_set_target_queue said each queue targets. Which thread a
    // queue's work runs on is its final target's: a serial queue aimed at the
    // main queue is the main thread's work. See targetsMainQueue.
    std::unordered_map<uint32_t, uint32_t> queue_targets_;
    bool targetsMainQueue(uint32_t queue) const;
    uint32_t forward_traps_[2] = {0, 0};
    bool forward_traps_known_ = false;

    // The guest's implementation of `name` for an object of its own, or 0.
    uint32_t guestImp(void* obj, const char* name) const;
    // The word at a handle, written now if it was left reading as no class;
    // see the definition.
    void nameHandleWord(uint32_t handle, void* obj);

    // The guest's AVCaptureVideoDataOutput delegate, the frame waiting for it,
    // and the shim that stands in front of it. AVFoundation calls the shim on
    // a queue of its own; deliverCameraFrame is what turns that round and
    // calls the guest from the pump instead. See the setter interception in
    // msgSend.
    //
    // The delegate is a weak reference, as AVFoundation's is: the output does
    // not retain its sample-buffer delegate, and measured on macOS one freed
    // by its owner reads back as nil. So it is written with objc_storeWeak
    // and read with objc_loadWeakRetained (nameCameraDelegate,
    // cameraDelegateRetained); read as a word it says only whether a delegate
    // is named, and reads null once that one has gone.
    void* camera_delegate_ = nullptr;
public:
    // Names the guest's sample-buffer delegate, weakly; null names none. The
    // setter's arm in msgSend, and m32run --observations.
    void nameCameraDelegate(void* delegate);
    // The delegate a frame would be given now, retained for the caller, or
    // null where none is named or the one named has gone.
    void* cameraDelegateRetained();
private:
    // The output the frames come from and the session the guest started, each
    // named weakly as the delegate is: the guest that closes its camera screen
    // lets go of both, and they go. The first is stood in for at every frame,
    // the second is what shutdown has to stop, taken at -startRunning; see the
    // note in msgSend.
    void* camera_output_ = nullptr;
    void* camera_session_ = nullptr;
    static void nameWeakly(void** slot, void* obj);
    static void* namedRetained(void** slot);
    void* camera_shim_ = nullptr;
    void* camera_queue_ = nullptr;  // the host queue the shim is called on
    // The camera the simulator does not have. IOS32_FAKECAMERA names what the
    // frames are -- a movie to loop, or nothing for a moving pattern -- and on
    // the simulator it is on by default, because there the alternative is not a
    // worse camera but no camera at all and no way to try an AR app off the
    // phone. See Ios32FakeCaptureDevice and startFakeCamera.
    void* fake_camera_device_ = nullptr;
    void* fake_camera_input_ = nullptr;
    void* fake_camera_timer_ = nullptr;
    void* fake_camera_reader_ = nullptr;  // AVAssetReaderTrackOutput, if a movie
    void* fake_camera_movie_reader_ = nullptr;  // the AVAssetReader it reads for, to cancel
    void* fake_camera_asset_ = nullptr;   // the AVAsset it reads, for restarting
    uint64_t fake_camera_frames_ = 0;
    // Whether to stand in for a camera at all, and the one device if so.
    bool fakeCameraWanted();
    void* fakeCameraDevice();
    void* fakeCameraInput();
    void startFakeCamera();
    void stopFakeCamera();
    // One frame, as the timer sees it: from the movie if there is one and it
    // still has frames, otherwise drawn -- in the pixel format the guest asked
    // its output for (fakeCameraFormat), from the frame after it asked.
    void* nextFakeCameraFrame();
    // The n-th drawn frame, in `format`: 640x480 and backed by an IOSurface,
    // as a camera's is, in a sample buffer whose format description is the
    // frame before's for as long as the two match. A camera's description is
    // one for every frame of a format, and the guest is handed a handle for it
    // (CMSampleBufferGetFormatDescription), so one a frame would be a handle a
    // frame. Retained for the caller. Not the phone's alone: m32run
    // --camera-frames draws with it.
    void* drawFakeCameraFrame(uint64_t n, uint32_t format);
    void* fake_camera_description_ = nullptr;  // CMVideoFormatDescriptionRef, retained
    // The format the movie's reader decodes to, so that a guest that asks for
    // another later is given it from the next frame.
    uint32_t fake_camera_reader_format_ = 0;
    // The movie opened at its start, in that format, and let go of.
    void openFakeCameraMovie();
    void closeFakeCameraMovie();
    // The pixel format the guest's -setVideoSettings: asked for, as
    // cameraFormatFor reads it; 0 until it asks. Written on the guest's thread
    // and read on the timer's.
    std::atomic<uint32_t> camera_format_asked_{0};
public:
    // The pixel format this side's camera makes its frames in, for the video
    // settings a guest gave its AVCaptureVideoDataOutput: the
    // kCVPixelBufferPixelFormatTypeKey it named, where that is one of the
    // three an iPhone's video data output makes -- kCVPixelFormatType_32BGRA,
    // kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange and ...FullRange -- and
    // otherwise the one it makes for a guest that names none, the first.
    static uint32_t cameraFormatFor(const void* settings);
    // -setVideoSettings: of an AVCaptureVideoDataOutput, as the guest sent it
    // (the send goes on to the output), and the format the next frame of this
    // side's camera is made in.
    void noteCameraSettings(const void* settings);
    uint32_t fakeCameraFormat() const;
    // m32run --camera-frames: a drawn frame, and that frame handed over as a
    // delegate is handed one -- the same two tokens, and the delivery's one
    // reference -- with no delegate to call. Answers the sample buffer's
    // token; cameraTokenRef(token, false) is the delivery letting go.
    void* drawFakeCameraFrameForProbe(uint64_t n, uint32_t format) {
        return drawFakeCameraFrame(n, format);
    }
    uint32_t takeCameraFrameForProbe(void* sample);
private:
    // The accelerometer a host without one does not have. A guest that names
    // itself UIAccelerometer's delegate is sent the readings of a phone lying
    // level, at the interval it asked for, where the host has no accelerometer
    // to send any. IOS32_LEVELACCEL=0 turns it off, =1 on even with one, and
    // =x,y,z sends that reading instead. See startLevelAccelerometer.
    void* level_accel_timer_ = nullptr;
    double level_accel_last_ = 0;
    uint64_t level_accel_sent_ = 0;
    // The host's uptime when this session's first reading was asked for, which
    // is where the readings' own clock starts. See levelReadingTimestamp.
    double level_accel_started_ = 0;
    bool levelAccelerometerWanted();
    void startLevelAccelerometer();
    void stopLevelAccelerometer();
    std::atomic<uint64_t> refused_after_death_{0};
    std::atomic<uint64_t> failed_while_alive_{0};
    // Symbol name -> the cell namedObjectCell made for it.
    std::map<std::string, uint32_t> named_cells_;
    // The empty std::string representation emptyStringRep made, or 0.
    std::atomic<uint32_t> empty_rep_cell_{0};
    // Whether the guest named its own animation callbacks inside the
    // +beginAnimations: block that is open now. See setAnimationDelegate: in
    // msgSend: what that arm fills in is the era's by-name delivery, and a
    // guest that has already said what it wants must not have it taken away.
    bool anim_start_named_ = false;
    bool anim_stop_named_ = false;
    // Every CMMotionManager the guest asked for readings, retained.
    //
    // CoreMotion goes on delivering to the handler block for as long as it is
    // started, and the block belongs to a session that has ended: the log of a
    // run that had finished with its guest an hour earlier still carried
    // "guest block 0xd704 FAILED: session has been shut down" a hundred times
    // a second, which is a hundred refused trampolines and a hundred NSLogs
    // per second for as long as the process lived -- paid for by whichever app
    // the person went on to play. Stopped at the teardown, like the camera and
    // the network work beside it.
    std::vector<void*> motion_work_;
    // And the framework singletons it made itself the delegate of. UIAccelerometer
    // is the one that matters -- it is +sharedAccelerometer, one per process,
    // and a guest that named itself its delegate is still named after the
    // session that named it is over. Pairs, because the selector that set it
    // is the selector that clears it.
    std::vector<std::pair<void*, void*>> singleton_delegates_;
    // The NSFileManager this session answers +defaultManager with.
    //
    // iOS 27's -[NSFileManager setDelegate:] traps -- brk #1, no exception,
    // nothing to catch -- when the receiver is the process-wide default
    // manager and the *program* was linked against the iOS 27 SDK. The
    // program is the launcher. Every guest here was linked in 2011, when
    // setting that delegate was ordinary, and dyld_program_sdk_at_least has
    // no way to be told which of the two it is being asked about.
    //
    // So a guest gets a manager of its own, which is Foundation's own advice
    // in the message behind that trap: "To use a delegate, create a non-global
    // instance of a FileManager." Nothing the guest can see distinguishes the
    // two -- every method is the same method, and the interceptions around
    // this one already work off the receiver rather than off the singleton --
    // and +defaultManager is documented as "the shared file manager object",
    // which this is, for the one process that reaches it this way.
    //
    // A guest that makes one of its own objects the delegate, so that
    // fileManager:shouldCopyItemAtPath:toPath: and
    // fileManager:shouldRemoveItemAtPath: decide what it installs, is the
    // case: on iOS 27 the emulator went down at that send, where on iOS 16
    // the same guest had run all along.
    void* guest_file_manager_ = nullptr;
    // The frame being handed to the guest. Touched only from the guest's own
    // context, so no lock: the pair below is where the other thread stops.
    void* camera_frame_ = nullptr;       // CMSampleBufferRef, retained
    void* camera_pixel_ = nullptr;       // its CVImageBufferRef, borrowed
    void* camera_connection_ = nullptr;  // AVCaptureConnection of that frame, retained
    // How many references the guest and the delivery hold between them. The
    // delivery takes one before the delegate is called and drops it after;
    // anything the guest retained keeps the frame -- and the tokens that name
    // it -- alive past the callback, which is the only way a delegate that
    // hands the buffer to a queue of its own can read it when the block runs.
    int camera_frame_refs_ = 0;
    // Guest cells the two tokens are, made once. Real addresses rather than
    // numbers so that a guest which dereferences one lands somewhere harmless
    // of ours instead of somewhere of its own.
    uint32_t camera_sample_token_ = 0, camera_pixel_token_ = 0;
    // The frame AVFoundation has delivered and the guest has not taken. One,
    // not a queue: a guest that is behind wants the newest frame, and a queue
    // would grow for as long as it stayed behind.
    void* camera_pending_ = nullptr;
    void* camera_pending_connection_ = nullptr;
    std::mutex camera_lock_;
    // The bridge lock, and only that now. See takeGuestTurn().
    std::recursive_timed_mutex guest_lock_;
    // How deep the thread that has it holds it, which a recursive mutex will
    // not say and handOverGuestTurn has to know to give the whole of it up.
    //
    // Per thread, and not because two threads hold it at once -- they cannot.
    // It is because enterBridge has to answer "do I already have this" without
    // taking anything, and a shared counter answers that question about
    // whoever holds it rather than about the caller.
    //
    // Since the turn stopped being this mutex, nothing takes it recursively:
    // enterBridge declines when this is non-zero and takeGuestTurn goes
    // through a BridgeSection like everything else. So it is 0 or 1, which is
    // what lets turn_free_ wait on this mutex at all -- a condition variable
    // releases a recursive mutex once, and once is all anybody holds.
    static thread_local int bridge_depth_;
    // How deep this thread is inside a host call it made out of guest code --
    // the ffi_call in msgSend, or the -invoke on the NSInvocation path. Per
    // thread for the same reason bridge_depth_ is: what it is asked is "am I
    // inside one of my own", and a shared counter answers about somebody else.
    //
    // Counted rather than flagged because a framework that calls back into the
    // guest may have the guest send it something else while it is in there,
    // and the way out has to be the way in exactly reversed. See HostCall and
    // answeringOwnHostCall.
    static thread_local int host_call_depth_;
    // Which host thread is inside guest code, published under guest_lock_.
    // An opaque per-thread token (&turn_token_), because what is being asked
    // is only ever "is it mine", and a thread id would cost a comparison
    // operator to answer the same question.
    const void* turn_owner_ = nullptr;
    // Waited on with guest_lock_, notified by every release of the turn. Not a
    // second lock: see takeGuestTurn.
    std::condition_variable_any turn_free_;
    // This thread's own recursion into the turn. Thread-local so that the
    // common take -- a callback sending a message that comes back through
    // another trampoline -- costs one load and takes nothing at all, which is
    // what the recursive mutex used to give for free.
    static thread_local int turn_held_;
    // Its address is the token above; the byte itself is never read.
    static thread_local char turn_token_;
    // Whether this thread's last first take of the turn waited for another
    // holder. See turnWasWaitedFor.
    static thread_local bool turn_was_waited_for_;
    // Threads blocked waiting for the turn right now. Read on the fast path of
    // every parking wait, so it is what keeps handOverGuestTurn free when no
    // framework thread is involved -- which is nearly every app.
    std::atomic<int> guest_turn_wanted_{0};
    // Of those, the ones on a host thread with no context of its own, which
    // would run with the main context's identity. See offerGuestTurn: a
    // holder inside a guest mutex may lend the turn to the rest.
    std::atomic<int> guest_turn_wanted_borrowed_{0};
    // Which tenure of the turn this is: bumped every time it is claimed, so
    // one number names "whoever has it now, until they give it back".
    //
    // A caller from a framework thread waits two seconds and then declines --
    // and while the guest is inside a call that will not come back for a
    // minute, every one of those waits runs out. A guest's load can do that
    // to a dispatch queue: 1,645 declines of one block over fifty seconds, 33
    // a second, each holding a libdispatch worker for two seconds. Steady
    // state is 66 workers occupied and the observed thread count was 64,
    // which is the limit -- so the queue was full of threads waiting for an
    // answer the first of them had already been refused, and the host's own
    // work queued behind them.
    //
    // So the wait is per tenure rather than per caller. The first waiter
    // still waits the full two seconds; once it has run out, this records
    // against which tenure, and every later caller finding the same tenure
    // still in place declines at once. Nothing that would have arrived
    // within the wait is lost: a tenure that ends frees the turn outright
    // (and the claim below is not consulted at all), and the next claim
    // gives the next caller its own full wait.
    //
    // Two things keep that from outliving its reason. A wait records the
    // tenure only if it was a callback's whole wait (kCallbackTurnWait): a
    // guest's idle pump let a four-millisecond wait run out against the thread
    // its game loop runs on, and every touch after it was declined
    // without a wait. And a caller declined that way leaves turn_asked_, which
    // the holder answers at its next offer by lending the turn -- a holder
    // whose call never returns otherwise hears from nobody again, because a
    // caller that does not wait is not counted in guest_turn_wanted_, and it
    // lends only to somebody counted there. Taking the lent turn back is a
    // claim, and the claim starts a tenure.
    uint64_t turn_tenure_ = 0;
    uint64_t turn_waited_out_ = 0;
    std::atomic<bool> turn_asked_{false};
    // How many callers took that shortcut, for the heartbeat.
    uint64_t turn_declined_fast_ = 0;
    // See bridgeCollisions(). Atomic because unlike every other counter here
    // it is written by a thread that has just been told it does not hold the
    // lock the others are written under.
    std::atomic<uint64_t> bridge_collisions_{0};
    uint64_t guest_turns_handed_over_ = 0, guest_turns_yielded_ = 0;
    // Which of the two refusals it was, and how deep the holder was when the
    // second one happened.
    //
    // 2,860 of 2,867 offers were refused "as unsafe" and the count could not
    // say which, so the next question -- is the guest really inside one of its
    // own mutexes 99.8% of the time, or is the counter that says so stuck
    // above zero -- had nowhere to be asked. A leak there disables the offer
    // permanently and looks exactly like a guest that never lets go.
    // Where the main context's lock count moved, by site. The count came to
    // rest at thirteen with the app idle at a title screen, which is not a
    // guest holding thirteen mutexes; one of the sites below adds without a
    // partner, and eight numbers say which in one run rather than in an
    // afternoon of reading.
    enum LockMove {
        kLockFastTake, kLockFastDrop, kLockSlowTake, kLockSlowDrop,
        kLockWaited, kLockHosted, kLockTakeover, kLockForget, kLockMoves
    };
    uint64_t lock_moves_[kLockMoves] = {};
    uint64_t guest_turn_offers_pumping_ = 0;
    uint64_t guest_turn_offers_locked_ = 0;
    // Turns the main context lent from inside a guest mutex, to waiters that
    // each have a context of their own.
    uint64_t guest_turn_offers_lent_locked_ = 0;
    // And the turns a context with an identity and a host thread of its own
    // lent from inside one, to anybody: no waiter reads as that context.
    uint64_t guest_turn_offers_lent_own_ = 0;
    uint32_t guest_turn_offers_depth_ = 0;  // the worst depth seen refusing
    // How many times the count above was found to be lying, and by how much.
    // See correctHeldCount.
    double held_count_checked_ = 0.0;
    uint64_t held_count_corrections_ = 0;
    uint32_t held_count_last_real_ = 0;      // what the last scan counted
    uint32_t held_count_last_said_ = 0;      // what the counter claimed then
    uint32_t held_count_overflow_ = 0;       // entries the scan could not see
    uint64_t held_count_corrected_by_ = 0;
    // How many guest mutexes `self` really owns, and the count put right when
    // it disagrees.
    //
    // The count is a hint by construction -- its own comment says so -- and it
    // is kept by incrementing on the way into a section and decrementing on
    // the way out, with both sides resolving *which* counter through
    // current_thread_ rather than through the owner identity the mutex is
    // actually recorded under. When those two disagree the pair lands on
    // different counters, the decrement saturates at zero on one and the
    // increment stays for ever on the other, and a hint that only ever grows
    // stops being a hint: offerGuestTurn refuses every offer from then on, so
    // a framework callback waiting to deliver never gets in.
    //
    // Measured rather than reasoned about: eight per-site counters over one
    // launch have the fast path dropping 6,878 more than it takes and the
    // slow path taking 896 more than it drops, with the main context's total
    // resting at thirteen while the app sat at a title screen.
    //
    // So the truth is asked for at the one place the answer decides anything,
    // which happens at most once every four milliseconds. Scanning the slot
    // table there is affordable where doing it per lock would not be.
    uint32_t correctHeldCount(uint32_t self, LockCount& n);
    // When the running callback last stood aside, and how many times it has.
    // Read and written only inside the bridge's section (offerGuestTurn takes
    // it before it looks), so a plain member says "how long has the guest
    // been held by whoever holds it now" without any synchronisation of its
    // own -- which is the question offerGuestTurn asks. See
    // kGuestTurnOfferInterval.
    double last_turn_offer_ = 0.0;
    // The same instant, readable without the bridge. offerGuestTurn is now
    // called every kDispatchPump traps as well as every slice, and taking
    // the lock only to find out it is not time yet is traffic on the one
    // lock a guest thread needs for its own traps. See offerGuestTurn.
    std::atomic<double> last_turn_offer_at_{0.0};
    uint64_t guest_turn_offers_ = 0, guest_turn_offers_declined_ = 0;
    // Turns lent across a blocking send and taken back, and the longest any
    // one of them was blocked for. See regainGuestTurn: a run-loop thread that
    // cannot get its turn back stops running its run loop, so this number is
    // how long the callbacks that loop was started to receive went undelivered.
    uint64_t turn_regains_ = 0;
    double turn_regain_worst_ = 0.0;
    // The condition the main context is spinning on and how far it has got
    // without the generation moving. Only the main context has these: a guest
    // thread parks on its trap instead, and its equivalents live on
    // GuestThread. See yieldGuestTurn.
    uint32_t main_wait_cond_ = 0;
    uint64_t main_wait_gen_ = 0, main_wait_spins_ = 0;
    // Main-context condition waits that ran out of kMainCondWaitSeconds.
    uint64_t main_cond_waits_given_up_ = 0;
    // And those that the signal ended, said for the first few.
    uint64_t main_cond_waits_signalled_ = 0;
    uint64_t off_main_calls_ = 0;
    // Calls answered by what their method became while they waited; see
    // noteMovedWhileWaiting.
    uint64_t moved_while_waiting_ = 0;
    // Declines, split by which side lost. Together they used to be one number
    // printed next to off_main_calls_ as "N arrived on a framework's own
    // thread, M declined", which reads as M of those N -- and in a run that
    // was measured it was the other way round entirely: all 26 that arrived
    // off-main ran, and every one of the 5 refused was the main thread waiting
    // on them.
    uint64_t off_main_declined_ = 0, main_declined_ = 0;

    // ---- borrowed identity: the probe before the change
    //
    // A framework callback arrives on a host thread the bridge has never seen.
    // current_thread_ is null there, so contextId() answers it with *the main
    // context's* identity -- see adoptGuestContext, which exists for this and
    // which nothing calls. Two host threads then give the same answer, and
    // `owner == self` succeeds for both: a guest mutex the main context holds
    // is not a mutex to that callback, it is a section it walks into.
    //
    // That is an argument, and an argument is not a count. Before binding an
    // identity to those threads -- which turns a race into a wait, and a wait
    // is the thing that can hang -- this asks whether the race is ever run.
    // Behind IOS32_CALLBACKID because the honest question is asked on the
    // guest mutex fast path, and that path is not somewhere to put a
    // thread_local read for nothing; the member below is checked first and
    // short-circuits.
    bool callback_probe_ = false;
    // Distinct off-main host threads that entered guest code with no context
    // of their own, and how many entries they made.
    std::atomic<uint64_t> borrowed_threads_{0}, borrowed_entries_{0};
    // First-acquires of a guest mutex made from inside one of those entries.
    std::atomic<uint64_t> borrowed_takes_{0};
    // The finding, if there is one: a depth above 1 on a mutex this entry has
    // not taken. The guest asked to enter a section, was told it was already
    // inside it, and it was not -- somebody else was. Nothing else in the
    // process can produce that, so a non-zero here is the failure itself and
    // not a sign of it.
    std::atomic<uint64_t> borrowed_false_recursions_{0};
    // ---- and the change the probe justified
    //
    // With IOS32_CALLBACKID on, --gmutex says it in one line without an app:
    //
    //   held by the main context, a host thread that adopted nothing:
    //   trylock took
    //
    // So an entry that would borrow adopts instead. Everything that follows
    // is machinery that already existed for guest threads and had no caller:
    // the identity makes `owner == self` false where it should be, the slot's
    // locks_held puts this context's depth on its own counter instead of the
    // main context's, threadForIdentity finds it so a takeover credits the
    // right holder, and own_host_thread_ sends a contended acquire to the one
    // branch that is a real wait.
    //
    // Bounded by the slots there are. adoptGuestContext answers 0 when they
    // are all live, and 0 is exactly today's behaviour -- a full pool
    // degrades to the borrow rather than to a refusal.
    bool callback_identity_ = true;
    std::atomic<uint64_t> callback_adoptions_{0}, callback_adoptions_full_{0};
    // And how many of the first were thread bodies given a slot out of the
    // guest's threads' room, the pool being full. See adoptGuestContext.
    std::atomic<uint64_t> callback_adoptions_lent_{0};
    // Contended acquires made from an adopted callback, and the ones that ran
    // out the bound and took the section over. The second is the number that
    // says whether the wait was the wrong answer.
    std::atomic<uint64_t> callback_mutex_waits_{0}, callback_mutex_seized_{0};
    // Waits that parked a context with a host thread of its own from inside a
    // call -- the turn lent for each. See the park in callGuest's trap loop.
    std::atomic<uint64_t> callback_parks_{0};
    // Set for the length of an entry that borrowed the main context's
    // identity, with the mutexes it really holds. Eight because a callback
    // that is inside eight guest critical sections at once has already told
    // us what we came to find out; past that the probe stops claiming.
    static thread_local bool borrowed_identity_;
    static thread_local uint32_t borrowed_held_[8];
    static thread_local uint8_t borrowed_held_n_;
    // Whether this host thread has been counted in borrowed_threads_.
    static thread_local bool borrowed_counted_;
    // Called from the guest mutex paths when the probe is on. `depth` is what
    // takeGuestMutexSlot answered.
    void noteBorrowedTake(uint32_t addr, uint32_t depth);
    void noteBorrowedDrop(uint32_t addr);
    // The callback the turn is inside, and when it took it, for a decline to
    // name. A Trampoline is allocated once and never freed while its bridge
    // lives, and its selector is never reassigned, so the pointer stays good
    // for as long as anyone can read it.
    std::atomic<const char*> turn_holder_{nullptr};
    std::atomic<double> turn_held_since_{0.0};
    // Idle pumps given up because a framework's thread had the turn, or was
    // queued for it.
    // Zero here with off_main_calls_ climbing is the state the lock was
    // supposed to prevent and did not: it says the pump and the callback were
    // never once in each other's way, which in a run measured meant they
    // overlapped.
    uint64_t idle_pumps_skipped_ = 0;
    uint64_t camera_frames_ = 0, camera_frames_dropped_ = 0, camera_frames_run_ = 0;
    void deliverCameraFrame();
    void deliverCameraFrameTo(void* delegate);
    // The frame in flight from here on: the two tokens, made the first time,
    // the frame and its image buffer behind them, and the delivery's
    // reference, which the frame arrives with.
    void takeCameraFrame(void* sample);
    // The live context's id in the scheme _pthread_self reports.
    uint32_t contextId() const;
    // The thread a pthread_self value belongs to, or null for the main context
    // and for anything the guest made up.
    GuestThread* threadForIdentity(uint32_t id);
    // The guest mutex `identity` is blocked on, or 0 -- for the main context
    // as well as for a thread. See GuestThread::waits_for.
    uint32_t contextWaitingFor(uint32_t identity);
    // Set while pumpThreads runs, on whichever thread, so that a second one
    // is not started on any. Written by the thread that has the bridge and
    // read by threads that have only the turn, so it is an atomic.
    std::atomic<bool> pumping_{false};
    uint64_t pumps_ = 0;
    // What pumps_ was when the guest last opened a UIView animation block, so
    // that a transition can say whether the run loop ran inside it.
    uint64_t anim_pumps_at_begin_ = 0;
    // ...and when it opened, so that "nothing ran inside it" can be told from
    // "something ran that this side does not count".
    double anim_opened_at_ = 0.0;
    // The era's transition, run from this side: the picture of the page that
    // is going away, which kind of turn was asked for, and how long the guest
    // said it should take. See the setAnimationTransition: arm.
    void* anim_curl_page_ = nullptr;  // UIImage, retained
    int anim_curl_kind_ = 0;
    double anim_duration_ = 0.0;
    // When the livelock report last ran, so that it fires on elapsed time
    // rather than on a pump count that a real stall never reaches.
    double last_pump_report_ = 0.0;
    // Set while the render callback is running, so that the guest call it makes
    // does not come back round and start another one.
    std::atomic<bool> pumping_audio_{false};
    // How many pumps -- pumpThreads or the audio pump -- are on this host
    // thread's own stack. pumping_ and pumping_audio_ say that one is running
    // somewhere, which is what keeps a second from starting on any thread;
    // whether the turn may be handed over is a question about this thread
    // alone. See offerGuestTurn.
    static thread_local int pumps_here_;
    struct PumpHere {
        PumpHere() { ++pumps_here_; }
        ~PumpHere() { --pumps_here_; }
        PumpHere(const PumpHere&) = delete;
        PumpHere& operator=(const PumpHere&) = delete;
    };
    // The turn kept for as long as this stands on this thread: an answer to a
    // question a framework asks with a lock of its own held.
    //
    // Handed over in the middle of one, the turn goes to a thread that may
    // want that lock next, for a change of a value or a new operation. It
    // waits there with the turn in its hand, the thread that has the lock
    // waits for the turn, and neither moves again. Not a rare meeting: a
    // networking library's serialiser observes itself as it is made, on
    // whatever thread makes it, while a crash reporter's queue makes
    // operations.
    //
    // What the guest's method waits for itself still lends the turn, a mutex
    // or a semaphore: there somebody else has to run.
    static thread_local int keeps_turn_here_;
public:
    struct KeepsTheTurn {
        const bool on;
        explicit KeepsTheTurn(bool on) : on(on) { keeps_turn_here_ += on; }
        ~KeepsTheTurn() { keeps_turn_here_ -= on; }
        KeepsTheTurn(const KeepsTheTurn&) = delete;
        KeepsTheTurn& operator=(const KeepsTheTurn&) = delete;
    };
private:
    // `body` run as the audio pump, unless one is already running somewhere.
    // The one place that sets pumping_audio_. True when it ran.
    template <typename F> bool asAudioPump(F&& body);
    // The guest's queue and render callbacks, run once that way.
    bool pumpAudioOnce();
    // How long a context that lent its turn from inside a pump waits for it
    // before it says so, and says so again at twice the wait. See
    // regainGuestTurn.
    static constexpr double kLentInPumpWarn = 5.0;
    // A mid-call offer that would have pumped the render callbacks found the
    // main context inside a guest mutex. The unlock that leaves it holding
    // none pumps them instead; see offerGuestTurn.
    std::atomic<bool> audio_at_unlock_{false};
    // Set while layOutGuestWindows runs, so that a layoutSubviews that itself
    // waits does not start another.
    bool laying_out_guest_windows_ = false;

    // Which bridge owns each import, remembered after the first call. The
    // symbol-to-bridge question is answered by string comparison and its answer
    // never changes, so asking it once per import instead of once per call is
    // the difference between a few hundred comparisons per bridge crossing and
    // none.
    enum class Route : uint8_t { Unknown, Gles, Al, Cg, Audio, Libc, Gen };
    std::vector<Route> route_;
    // The generated table's handler for an import, resolved on the call that
    // first reached it and kept beside its route. The table is thousands of
    // entries and a binary search per trap would undo the point of route_.
    std::vector<gen::Handler> gen_handler_;
    // Whether an import is a hand-written creation that takes its allocator
    // first, asked of the name once: 0 not asked, 1 no, 2 yes. See
    // makesWithAllocator.
    std::vector<uint8_t> makes_with_allocator_;
    // And, for the imports libc owns, where in its chain the arm that answers
    // them lives. Same argument as route_ one level down: route_ gets a trap
    // to the right bridge in O(1) and this gets it to the right arm, instead
    // of walking up to 474 symbol comparisons to find one that was never
    // going to move. Filled by classifyImports: at the load for the imports,
    // and at its first call for a trap handed out later (a 0 until then,
    // which is the top of the chain). Empty before the load, and empty means
    // every call starts at the top exactly as it used to.
    std::vector<uint16_t> libc_entry_;
    uint16_t libcEntry(uint32_t import_index) const {
        return import_index < libc_entry_.size() ? libc_entry_[import_index] : 0;
    }
    // The same for GlesBridge::call's switch: the case of the first arm that
    // names a GL import, worked out once by GlesBridge::entrySection. A game
    // makes ninety thousand GL calls a second, and each walked up to three
    // hundred arms and two tables of names to find its own. Filled by
    // classifyImports as libc_entry_ is; kEntryLookUp before that and past
    // the table, which has GlesBridge ask its table on the call.
    std::vector<uint16_t> gles_entry_;
    uint16_t glesEntry(uint32_t import_index) const {
        return import_index < gles_entry_.size() ? gles_entry_[import_index]
                                                 : GlesBridge::kEntryLookUp;
    }
    // Whether an import is one of the five sleeps or a Mach send/receive,
    // which dispatch asks of every trap that reaches its head -- a GL call's
    // and a CoreGraphics call's alike -- before any bridge is asked anything.
    // Asked of the name there, that was seven out-of-line Sym compares a
    // trap. Filled by classifyImports; kWaitsUnread before that, which has
    // dispatch ask the name. See waitsOfImport.
    enum : uint8_t { kWaitsNot = 0, kWaitsMach = 1, kWaitsSleep = 2, kWaitsUnread = 0xFF };
    std::vector<uint8_t> import_waits_;
    // Which imports take no block of the heap and keep it: see makesNothing.
    std::vector<uint8_t> makes_nothing_;
    static uint8_t waitsOfImport(const std::string& sym);
    // What an import's name says about the guest's references, by import --
    // an answer the guest owns under the Create Rule, an argument it hands to
    // CFAutorelease, or one it gives back or takes through a typed release or
    // retain. Filled by classifyImports, with a trap handed out later read on
    // its first call (lateImportOwnership), and read by dispatch, which is
    // where the guest's ledger is told; see there.
public:
    enum : uint8_t {
        kAnswersOwned = 1,
        kAutoreleasesArgument = 2,
        kReleasesArgument = 4,
        kRetainsArgument = 8,
        kOwnershipUnread = 0x80,
    };

private:
    std::vector<uint8_t> import_ownership_;
    uint8_t lateImportOwnership(uint32_t import_index);
    BridgeResult dispatchBody(Interpreter& interpreter, uint32_t import_index);
    // And the same for dispatch's own chain, which is the one an ObjC runtime
    // call, a GCD call or an ARC retain reaches after the route says no other
    // bridge owns the symbol.
    std::vector<uint16_t> objc_entry_;
    uint16_t objcEntry(uint32_t import_index) const {
        return import_index < objc_entry_.size() ? objc_entry_[import_index] : 0;
    }
    // The lowest case in dispatch's switch that could claim this name, or 0
    // for a name it does not spell out. A bisection of a generated table:
    // asked once per import at load, never on a trap. See the table in
    // objc_bridge.mm, and LibcBridge::entrySection, which is the same thing
    // one level down and shares IOS32_SECTIONS=0.
    static uint16_t dispatchSection(const std::string& sym);
    // One count per import, for IOS32_SYMHIST. Sized only when asked for, so
    // the test in dispatch is against an empty vector the rest of the time.
    // Atomic because the counter is now bumped from the unlocked path as well,
    // and a histogram that under-counts the very symbols it exists to justify
    // taking off the lock would be worse than no histogram.
    std::vector<std::atomic<uint64_t>> sym_hits_;
    // Whether those counters are being kept. Always allocated, so the vector's
    // storage never moves under a reader; only this flips, and it is one
    // predictable load on the trap path -- exactly what the `empty()` test it
    // replaces cost.
    //
    // Turned on by IOS32_SYMHIST, and also by the stall watch the first time it
    // finds the guest stuck: a stall that lasts tens of seconds has all the
    // time in the world to be counted, and the question it leaves -- "which
    // trap is it taking" -- is the one nothing could answer on a device, where
    // no environment variable can be set.
    mutable std::atomic<bool> counting_traps_{false};
    // The counts as of the last heartbeat, so a report can be a delta rather
    // than a total. Read and written only by the stall watch.
    mutable std::vector<uint64_t> sym_hits_last_;
    void reportTrapsSinceLast() const;
    void reportSendsSinceLast();
    // When the list reportSendsSinceLast reads was last started again, or 0
    // for a list that has counted since the session began.
    double sends_counted_since_ = 0.0;
    uint64_t dispatches_ = 0;

    // Which imports may be answered without entering the bridge's critical
    // section, and by what. Built once at load by classifyImports(), read-only
    // afterwards, and empty until then -- an empty vector answers "everything
    // needs the lock", which is the safe direction and the behaviour the tree
    // had before any of this.
    // Sjlj is its own kind rather than one more Libc entry: the point of it is
    // to skip LibcBridge::call's chain as well as the bridge's lock, because
    // the two symbols it answers sit seven thousand lines into that chain and
    // are the hottest traps a C++ guest makes.
    enum class Unlocked : uint8_t { No = 0, Self, SelfPort, Libc, SjljPush, SjljPop };
    std::vector<Unlocked> unlocked_;
    // And the shorter list again: which of them the interpreter answers inside
    // its own loop, without stopping at all. Built beside unlocked_ from the
    // same table and gated by the same IOS32_SJLJ_FAST, but kept as its own
    // array rather than shared, because the two say different things -- "needs
    // no bridge lock" is a weaker claim than "needs no bridge" -- and a symbol
    // that gains the first must not gain the second by inheritance. Empty until
    // the image is loaded, and empty means every trap stops as it always did.
    std::vector<FastImport> interpreter_fast_;
    // And the imports whose one body is the library's -- libm, OSAtomic, the C
    // strings that write, the rest of libgcc, std::string::compare, the time
    // of day -- a byte each, the kind ios32_import_kind gave its name, which
    // the Rust loop answers where it arrives at one (Ios32ImportTable). The
    // same switch as interpreter_fast_, IOS32_ARITH_FAST=0, empties it; the
    // bridge answers them through the same body either way (LibcBridge::call,
    // kEntryRust). import_table_ is what an interpreter is handed of it.
    std::vector<uint8_t> import_kinds_;
    Ios32ImportTable import_table_ = {};
    // The answers of pthread_self, pthread_getspecific, pthread_setspecific
    // and ___error, for the interpreter's loop to call without a stop
    // (FastImportTable::answer): this bridge's own bodies -- contextId and
    // LibcBridge's getSpecific, setSpecific and errnoAddress, which the arms
    // call too -- asked as the loop may ask them, outside the section. See
    // dispatch_fast.mm.
    static bool answerInLoop(void* bridge, FastImport op, CpuState& cpu);
    // Which of the guest's own mutex operations an import is, decided once
    // beside unlocked_ and for the same reason: the fast path may not spend
    // anything on the name. Empty until the image is loaded, and empty means
    // every acquire takes the long way, exactly as it did before.
    //
    // Only the three that an uncontended answer exists for. init and destroy
    // move ownership for somebody else and are rare; they stay where they
    // were.
    // ReadLock and ReadTry are an rwlock's rdlock and tryrdlock: the same
    // acquire, and the acquire also says the hold is a read.
    enum class MutexOp : uint8_t { No = 0, Lock, Unlock, Try, ReadLock, ReadTry };
    std::vector<MutexOp> mutex_op_;
    // IOS32_GUEST_MUTEX=0 puts the old no-op answer back. A member rather
    // than a function-local static because both the fast path and the block
    // in dispatch have to read the same one; see the block for what the
    // switch is for.
    bool guest_mutex_real_ = true;
    // IOS32_MUTEX_FAST=0, the losing arm. Off, the block sits where it always
    // sat in dispatch's chain and every acquire takes the bridge's section
    // and the table lock. See classifyImports.
    bool mutex_fast_ = true;
    // Every table above, for every import at the load -- or, given the index
    // of a trap Loader::trapForSymbol handed out afterwards, for that one.
    // The tables are as long as the import table can get, so a late trap has
    // its entries waiting; classifyLateImport fills them at its first call.
    void classifyImports(uint32_t late = UINT32_MAX);
    void classifyLateImport(uint32_t import_index);
    // An uncontended acquire or release, answered with no bridge section, no
    // table lock and no lookup that is not a compare-and-swap. False for
    // everything else, which then takes the section and the old path with
    // nothing changed. See GuestMutex.
    bool fastGuestMutex(Interpreter& interpreter, uint32_t import_index,
                        BridgeResult& r);
    // The fast path itself. True when the trap was answered -- including when
    // the shim declined it, which is an answer -- and false only to say "this
    // is not on the list, take the section and do it properly". The one trap
    // in kDispatchPump that has to reach the pump never gets here at all; see
    // dispatch().
    bool dispatchUnlocked(Interpreter& interpreter, uint32_t import_index,
                          BridgeResult& r);
    // The guest's own pthread mutexes and rwlocks, lifted out of dispatch's
    // chain so that they can be reached in O(1) behind Sym::pthreadPrefix.
    // True when the trap was answered. See dispatchGuestMutex.
    bool dispatchGuestMutex(Interpreter& interpreter, const Sym& sym,
                            BridgeResult& r);
    // pthread_t stand-ins. Never dereferenced by the guest, only compared.
    static constexpr uint32_t kThreadIdBase = 0x54000000u;
    // pthread_self for the context that is not one of the guest's own threads.
    // Allocated in the constructor rather than on first use: contextId() is
    // answered outside the bridge's critical section now, and a lazy
    // allocation there would be an arena bump with nothing holding the arena.
    uint32_t main_identity_ = 0;
    // A Mach thread_suspend outstanding on the main context, which has no
    // hostedThreadMain to park in -- so it parks at the trap that brought it
    // into the bridge instead. See parkMainContext.
    std::atomic<uint32_t> main_suspends_{0};
    // The main context's GuestThread::stopped_by and stops_asked.
    std::atomic<uint32_t> main_stopped_by_{0};
    std::atomic<uint32_t> main_stops_asked_{0};
    // The interpreter it is parked with, published only while it is parked and
    // cleared on the way out. That is the whole of what makes reading its
    // registers safe: a pointer that exists only while nothing is moving them.
    std::atomic<Interpreter*> main_parked_interpreter_{nullptr};
    void parkMainContext(Interpreter& interpreter);
    // What a collector actually did with all of this, counted rather than
    // inferred. A stop-the-world is a sequence -- list the threads, ask each
    // whether it is stopped, stop the ones that are not, read their registers
    // -- and until these existed the only evidence any of it had run was the
    // line printed when a step of it was refused. An app that crashes before
    // the first collection and an app whose collections all succeed left
    // exactly the same log, which is the difference this answers.
    uint64_t mach_lists_ = 0;     // task_threads
    uint64_t mach_asks_ = 0;      // thread_info, answered
    uint64_t mach_stops_ = 0;     // thread_suspend, granted
    uint64_t mach_stops_refused_ = 0;
    uint64_t mach_reads_ = 0;     // thread_get_state, answered
    uint64_t mach_reads_refused_ = 0;
public:
    void countMachList() { ++mach_lists_; }
    void countMachAsk() { ++mach_asks_; }
    void countMachStop(bool granted) {
        if (granted) ++mach_stops_; else ++mach_stops_refused_;
    }
    void countMachRead(bool answered) {
        if (answered) ++mach_reads_; else ++mach_reads_refused_;
    }
private:
