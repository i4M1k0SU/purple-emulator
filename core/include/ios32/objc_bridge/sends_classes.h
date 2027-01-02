// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: msgSend() and what it asks, what the guest is, classes, protocols and displaced methods.
    // `super2` picks which of the two super sends the caller is: the class in
    // the objc_super struct is the *calling method's own* class for
    // objc_msgSendSuper2 and the superclass to start at for
    // objc_msgSendSuper. Ignored unless `super`.
    BridgeResult msgSend(Interpreter& interpreter, bool super, bool stret,
                         bool super2 = true);
    // The send itself; msgSend is this and then the ledger. See msgSend.
    struct CachedSel;
    BridgeResult msgSendBody(Interpreter& interpreter, bool super, bool stret,
                             bool super2, const CachedSel& cs);
    // +[NSException raise:format:] and its va_list form, offered to the
    // guest's own @catch as a framework's raise is. True with the guest landed
    // in its handler; false otherwise, with `why` set when the unwind itself
    // had something to say. See the definition.
    bool raiseGuestNSException(Interpreter& interpreter, const std::string& name,
                               const std::string& reason, std::string* why);
    // The reason a device's -doesNotRecognizeSelector: raises with, for a
    // receiver and the guest's word for it. See the definition.
    std::string unrecognizedSelectorReason(const void* receiver, uint32_t handle,
                                           const char* sel) const;
    // A host object the guest was handed by a send whose name says the
    // reference is the guest's own, written into its ledger. See msgSend.
    void noteOwnedResult(uint32_t receiver, uint32_t result, bool init_family);
    // The answer of any other send, where its handle was made for it.
    void noteShownResult(uint32_t result);
    // Whether that is how the guest came to have this object.
    bool onlyShown(const void* obj) const;
    // An NSAutoreleasePool the guest has sent -release, freed without being
    // popped. See the definition.
    void disposeOfGuestPool(void* pool);
    // Where and in which call into the guest a pool of the guest's was made,
    // and whether its boundary can still be on this thread's stack. See
    // guestPoolIsOpenHere.
    void noteGuestPoolMade(const void* pool);
    bool guestPoolIsOpenHere(const void* pool);
    // Whether a pool's -release may reach the pool and pop it. See the
    // definition.
    bool guestPoolReleasePopsHere(const void* pool, const void* cls, uint32_t handle);
    std::atomic<uint64_t> pool_releases_popped_{0};
    // Fallback for signatures the hand-built libffi path cannot describe:
    // struct returns and floating-point arguments.
    // `named_widths` is whether the table by class or the lists may know the
    // selector (CachedSel::kNamedWidths); clear, with no exchange, neither is
    // asked.
    BridgeResult msgSendInvocation(Interpreter& interpreter, void* receiver, void* sel,
                                   void* method, bool stret, bool named_widths = true);
    // What both ways of sending do with a raise out of a framework method:
    // offered to the guest's own @catch, and a failed send otherwise. The
    // exception is an NSException*, already the caller's to forget.
    BridgeResult hostSendRaised(Interpreter& interpreter, void* receiver, void* sel,
                                void* exception);
    // A send with nothing after _cmd whose answer is a small struct of
    // doubles -- a size, a point, a rectangle -- made as a typed call rather
    // than through NSInvocation. False where it is not this send's to answer,
    // and then nothing has been done. See the definition.
    // `widths_cls` is the class to ask the table by class by, for a selector
    // it may know, and null for any other.
    bool msgSendPlainStruct(Interpreter& interpreter, void* receiver, void* sel,
                            void* method, const char* enc, BridgeResult& result,
                            const void* widths_cls = nullptr);
    // What a Method's encoding and body said the last time they were read,
    // for msgSendPlainStruct. `doubles` is zero for a method that is not one
    // of these; `narrowed` has a bit for each double the guest holds as a
    // float. The encoding and the body are kept to be compared, since a Method
    // can be given another body.
    struct PlainStruct {
        const char* enc = nullptr;
        const void* imp = nullptr;
        // The table by class's entry it was read with, which can lay the
        // struct out otherwise than its name does.
        const void* guest = nullptr;
        uint8_t doubles = 0;
        uint8_t narrowed = 0;
    };
    std::unordered_map<const void*, PlainStruct> plain_structs_;
    uint64_t plain_struct_sends_ = 0;
    // Whether a send of `sel` to a framework's Method, read as `enc`, is one
    // the libffi path carries whole: every argument and the return of a kind
    // it already widens and narrows. False leaves the send to NSInvocation.
    // See the definition.
    bool sendIsTyped(void* method, void* sel, const char* enc);
    // What sendIsTyped said of a Method the last time it was read. The
    // encoding, the body and the selector are kept to be compared, as
    // PlainStruct keeps them.
    struct TypedSend {
        const char* enc = nullptr;
        const void* imp = nullptr;
        const void* sel = nullptr;
        bool typed = false;
    };
    std::unordered_map<const void*, TypedSend> typed_sends_;
    // The shape of a send the libffi path is about to make -- a SendShape,
    // which only the bridge's own source can name: the encoding as the
    // marshaller reads it and the call as libffi is told of it. Never null;
    // one that could not be read says why. `own_encoding` is whether `enc`
    // is the Method's own and not a signature the receiver was asked for.
    // See the definition.
    // `cls` is the class the method was looked up in, which the table by
    // class is asked by.
    const void* sendShapeFor(void* method, void* sel, const char* enc, bool own_encoding,
                             const char* sel_name, const char* exchanged, bool named_widths,
                             const void* cls);
    // The shape a Method's send had the last time, and what it was read
    // from: the encoding, the body, the selector, the name the selector
    // was exchanged with and the table by class's entry, each kept to be
    // compared.
    struct SentShape {
        const char* enc = nullptr;
        const void* imp = nullptr;
        const void* sel = nullptr;
        const char* exchanged = nullptr;
        const void* shape = nullptr;
        const void* guest = nullptr;
        // The class the entry was found for; a send of a selector the table
        // may know to an object of another class asks again.
        const void* cls = nullptr;
    };
    std::unordered_map<const void*, SentShape> sent_shapes_;
    // The table by class's entry for a send of `sel` (named `sel_name`) to
    // an object of `cls`, or of the name it was exchanged with: a
    // GuestWidths, or null. See the definition.
    const void* guestWidthsFor(const void* cls, const void* sel, const char* sel_name,
                               const char* exchanged);
    // What guestWidthsFor found for each class, selector and exchanged name
    // it was asked of, null included: the walk up the class's chain by name
    // is made once for each.
    struct ClassAndSelector {
        const void* cls;
        const void* sel;
        const char* exchanged;
        bool operator==(const ClassAndSelector& o) const {
            return cls == o.cls && sel == o.sel && exchanged == o.exchanged;
        }
    };
    struct ClassAndSelectorHash {
        size_t operator()(const ClassAndSelector& k) const {
            return std::hash<const void*>()(k.cls) ^
                   (std::hash<const void*>()(k.sel) * 0x9e3779b97f4a7c15ull) ^
                   (std::hash<const void*>()(k.exchanged) * 0xc2b2ae3d27d4eb4full);
        }
    };
    std::unordered_map<ClassAndSelector, const void*, ClassAndSelectorHash> guest_widths_seen_;
    // Every send msgSendInvocation was asked to make; see invocationSends.
    uint64_t invocation_sends_ = 0;
    // What both ways of sending say of a struct they have just written into
    // the guest's buffer: a touch's point, and the trace line. See the
    // definition.
    void noteStructReturned(Interpreter& interpreter, void* receiver, void* sel,
                            const uint8_t* guest, uint32_t guest_size);
    void returnToGuest(Interpreter& interpreter, uint32_t value);
    // Notices when a message just handed the guest something that will go on
    // running by itself, and keeps hold of it for the teardown.
    void noteScheduledSource(const char* sel_name, void* result);
    // The same, for work CFNetwork will go on running after the session ends.
    void noteNetworkWork(const char* sel_name, void* result);
    // Notices when a message just entered the guest into a register the process
    // keeps, so the teardown can take it back out again.
    void noteRegistration(void* receiver, const char* sel_name,
                          const std::vector<uint64_t>& args);
    // Brings a movie player the guest just presented back into the rectangle
    // the rest of the guest draws in. See the definition.
    void confinePresentedMovie(void* receiver, const char* sel_name,
                               const std::vector<uint64_t>& args);
    // Loads the visible child of a container controller whose view the guest
    // just put into a window, as the era's UIKit did on the spot. See the
    // definition.
    void loadVisibleChildOnArrival(void* receiver, const char* sel_name,
                                   const std::vector<uint64_t>& args);
    // Tells the launcher that a controller's view has just gone into a
    // window by this send, which is where UIKit of the guest's era turned
    // it. See the definition.
    void noteAControllerViewInItsWindow(void* receiver, const char* sel_name,
                                        const std::vector<uint64_t>& args);
    // Cuts a view controller's root view down to the screen the guest believes
    // in, UIKit having measured the real one. See the definition.
    void fitControllerView(void* receiver);
    // The view of a controller UIKit left upright in an app that is in
    // landscape; see left_upright.mm. Main thread only.
    bool leavesItsViewUpright(void* controller);
    void leaveUprightInItsWindow(void* window, void* controller);
    void noteAnUprightViewInAnother(void* receiver, void* view);
    bool placeAViewLeftUpright(void* receiver, const char* sel, float* words);
    int placeOfAViewLeftUpright(void* receiver, const char* sel, float* answer);
    // The same for a transform of the layer of a view this side has turned.
    bool transformUnderATurnOfOurs(void* layer, float* words, int floats, bool given);
    void standUprightIfTurnedForIt(void* receiver, void* into, const float* turn);
    bool keepAControllersViewLevel(void* receiver, const char* sel, float* words);
    // See the definition: the rotation callbacks UIKit stopped sending in
    // iOS 8, delivered once per controller. `came_again` for one that is being
    // presented, whose view is turned each time it is, heard or not.
    void tellControllerWhichWayUp(void* receiver, bool came_again = false);
    // The same telling made before this returns, where it is still to be made:
    // false for a controller told already, or told nothing ever. One that is put
    // off -- its view is in no window yet -- is made later as before.
    bool tellControllerNow(void* controller);
    // See the definition: the launcher already fitted the guest inside the
    // device's insets, so applying them again inside it is applying them twice.
    void keepControllerOutOfTheSafeArea(void* receiver);
    std::unordered_set<const void*> safe_area_cancelled_;
public:
    // ...and again when UIKit has changed what it hands the controller.
    void measureTheSafeAreaAfresh(void* controller);
private:
    // The guest's own word about the twenty points at the top of the screen it
    // was drawn for. See the definition; it is where its bars belong.
public:
    bool guestHidesTheStatusBar();

private:
    // Atomic, as each flag below that says an answer was read: the answer is
    // written first and the flag after it, and the launcher's main thread
    // reads them beside the guest's own threads, so the two stores must be
    // seen in that order.
    std::atomic<bool> status_bar_asked_{false};
    bool status_bar_hidden_ = false;
    // What the guest last told -[UIApplication setStatusBarHidden:], in any
    // of its three spellings: -1 while it has said nothing, and then the
    // Info.plist's word stands. Read by -statusBarFrame and the archived-view
    // rule (guestShowsTheStatusBarNow), and by the launcher's own bar for a
    // guest whose controllers do not decide its bar (guestShowsItsBarToTheHost);
    // where the guest's bars belong goes on being decided by
    // guestHidesTheStatusBar.
    int status_bar_set_hidden_ = -1;
    // Whether the guest's controllers decide its bar, asked once; and their
    // last answer, -1 while none is known. See guestBarIsItsControllers and
    // askTheControllersAboutTheBar.
    std::atomic<bool> bar_by_controllers_asked_{false};
    bool bar_by_controllers_ = false;
    int controllers_hide_bar_ = -1;
    // Whether a question to the controllers is queued for the main thread
    // already, from a guest thread's -setNeedsStatusBarAppearanceUpdate; and
    // whether one is being asked now, which a getter of the guest's that sends
    // -setNeedsStatusBarAppearanceUpdate itself does not start again.
    std::atomic<bool> bar_ask_pending_{false};
    bool asking_about_the_bar_ = false;
    // The guest's last -setStatusBarStyle:, in either spelling, -1 while it
    // has said nothing; and its Info.plist's UIStatusBarStyle, read once.
    int status_bar_style_set_ = -1;
    std::atomic<bool> status_bar_style_asked_{false};
    int status_bar_style_ = 0;
    // How many views UIKit's -loadView made with no size this session has
    // said it gave a size; see madeViewSaid.
    int made_views_said_ = 0;
public:
    // Whether the guest has a status bar on its screen now: its last word to
    // -setStatusBarHidden:, or its Info.plist's where it has said none. What
    // its application frame is short of; see fitArchivedViewToScreen.
    bool guestShowsTheStatusBarNow();
    // Where that bar is in `orientation`, as -[UIApplication statusBarFrame] answers
    // it there. False where it is not up, or its place is not known.
    bool statusBarFrameIn(int orientation, float out[4]);
    // Whether a view UIKit's -loadView made with no size, given the size of
    // the era's application frame, is still to be said this session: true
    // the first `n` times asked. Per session, so that the second app a
    // launcher runs says its own. See fitMadeViewToScreen.
    bool madeViewSaid(int n) { return made_views_said_ < n ? ++made_views_said_, true : false; }
    // Whether its view controllers decide the guest's bar, as iOS 7 had them
    // decide it for an app built against it. See the definition.
    bool guestBarIsItsControllers();
    // The word the launcher's own bar follows: the controllers' last answer
    // for a guest whose controllers decide it (its Info.plist's until one is
    // known), and guestShowsTheStatusBarNow for any other. See HostStatusBar.
    bool guestShowsItsBarToTheHost();
    // Asks the guest's controllers whether its bar is hidden, as UIKit asked
    // them -- see controllerDecidingTheBar -- and keeps the answer, saying it
    // in the log when it changes. On the main thread, with the guest's turn
    // held by the caller; nothing for a guest whose controllers do not decide
    // its bar. The caller tells the launcher, through
    // tellTheHostIfItsBarWordChanged.
    void askTheControllersAboutTheBar();
    // Calls the status bar hook (see setGuestStatusBarHook) when
    // guestShowsItsBarToTheHost now says other than `showed`.
    void tellTheHostIfItsBarWordChanged(bool showed);
    // The guest's status bar style now, as a UIStatusBarStyle number: its last
    // -setStatusBarStyle:, or its Info.plist's UIStatusBarStyle. What the
    // launcher's bar looks like over a guest that shows its own; see
    // HostStatusBar.look.
    int guestStatusBarStyleNow();
    // Whether the guest was built against iOS 7 or later, which is how UIKit
    // itself decided whether an app's views go behind its bars. See the
    // definition; the launcher's opaque bars are why it is asked.
    bool guestDrawsBehindItsBars();
private:
    std::atomic<bool> behind_bars_asked_{false};
    bool behind_bars_ = false;
    bool before_clang_asked_ = false;
    bool before_clang_ = false;
    bool fixed_offsets_asked_ = false;
    bool fixed_offsets_ = false;
    std::unordered_map<const void*, uint32_t> fixed_ivar_at_;
    // How far such a class's ivars were moved past the guest's own numbers,
    // as the guest's runtime would have moved them; see materialiseClass.
    std::unordered_map<const void*, uint32_t> fixed_slide_;
    // The framework ivar offset symbols this session's image imports, each
    // with the cell its import sites were pointed at. See frameworkIvarCell.
    struct FrameworkIvarImport {
        std::string key;    // "Class.ivar"
        const void* owner;  // the framework class
        uint32_t cell;
    };
    std::vector<FrameworkIvarImport> framework_ivar_imports_;
    void addFrameworkIvarRoom(void* cls, void* native_super);
public:
    // `_OBJC_IVAR_$_<FrameworkClass>.<ivar>`: the cell such an import is bound
    // to, or zero where the symbol is not one. The cell holds nothing until
    // layOutFrameworkIvars has run.
    uint32_t frameworkIvarCell(const std::string& symbol);
    void layOutFrameworkIvars();
private:
    bool era_version_asked_ = false;
    std::string era_version_;
    // See the definition: the launcher's bar sweep, asked for again when the
    // guest builds chrome after the launch-time ones have run.
    void settleGuestChrome(void* receiver);
    void noteABarsWord(void* receiver, const char* sel_name, uint32_t value);
public:
    // The same on the next turn, whatever was built.
    void settleGuestBarsSoon();
    // Whether a bar of the guest's is one its page begins behind. See the
    // definition. Main thread only.
    bool barIsSeenThrough(void* bar);
    // The view a bar tells of as its ground, to paint it on where UIKit draws none; null for one an
    // app has taken out. See control_parts.mm.
    void* groundOfABar(void* bar);
    // Whether a bar's item is a space that does not grow, which an item does not tell.
    bool isAFixedSpace(void* item);
private:
    bool chrome_settle_pending_ = false;
    // The screen a guest has just presented, settled on the turn after. See
    // the definition: neither the safe area it was handed nor the bar it built
    // exists at the call that asks for it.
    void settleGuestPresentation(void* presented);
    // Has the presentation (`up`) or the dismissal of `controller`, which UIKit
    // has just been asked for, made before the call returns. See the
    // definition.
    void finishTransition(void* controller, bool up, bool animated);
    // Main thread only: the run loop is being turned for one of those, and
    // nothing of the guest's but the transition is to run.
    bool in_transition_turn_ = false;
    // Those asked for in such a turn, each controller retained: the turn goes
    // on until they are made too.
    struct TransitionAsked {
        void* controller;
        bool up, animated;
    };
    std::vector<TransitionAsked> transitions_asked_;
    // A presented controller that supports no landscape, on a landscape
    // screen: its view given the upright screen's shape and a quarter turn.
    // See the definition.
    void standAPortraitModalUpright(void* presented);
    // Whether a controller about to be presented is the guest's screen rather
    // than the launcher's or UIKit's. See the definition: the test is the
    // tree, because a storyboard presents a container UIKit built.
    bool guestOwnsController(void* controller);
    // A presentation of the guest's that UIKit put off until a transition
    // under way is done, with its presenter, each retained. The end of the
    // session keeps the one still waiting whole; see the definition.
    void noteWaitingPresentation(void* shown, void* presenter);
    std::vector<std::pair<void*, void*>> waiting_presentations_;
    std::unordered_set<const void*> rotation_told_;
    // The telling queued for each of them, kept so that it can be made ahead
    // of the turn of the main queue it waits for: see
    // tellControllerAsItsViewGoesIntoItsWindow. Main thread only.
    std::unordered_map<const void*, std::shared_ptr<std::function<void()>>> rotation_waiting_;
    // The controllers told there, and what isATurnToldAlready keeps of each.
    // Main thread only.
    std::unordered_map<const void*, long> turned_in_window_;
    TurnTeller turn_teller_;
    // The controllers that said yes there, and to which orientation; see
    // controllerTurnedTo.
    std::unordered_map<const void*, long> rotation_accepted_;
    // Whether there has been one, though it may be gone by now.
    bool one_controller_turned_ = false;
    // What the guest was told as a controller's view went into its window, and
    // after how many turns of the device: see controller_orientation.mm. Main
    // thread only.
    std::unordered_map<const void*, std::pair<int, uint64_t>> controller_entered_;
    void noteWhatAControllerEnteredUnder(void* window, void* controller);
    // The controllers whose views went straight into a window of the guest's,
    // each with how many had before it, and one. Main thread only.
    std::unordered_map<const void*, uint64_t> controller_came_;
    uint64_t controllers_came_ = 0;

    int orientationAWindowTurnedTo(void* window) const;
    int orientationAControllerAnswers(void* controller, int told, int ahead);
    void tellDelegateWhichWayUp();
    // The guest's controllers UIKit has sent -viewWillAppear: and not yet
    // -viewDidAppear:, a disappearance or -dealloc. Main thread only, as
    // UIKit's appearance calls are; see the root arm of msgSendBody.
public:
    void noteAppearanceCall(const void* controller, const std::string& selector);
    // The controllers whose views are in `view`, about to be moved by a window
    // that is given its root: told that they appeared by now, they hear nothing
    // more of it until UIKit says that one goes. Main thread only.
    void controllersAreMoved(void* view);
    bool saidOfAMoveAlone(const void* controller, const std::string& selector);
    // UIKit says that it goes, whether or not its class has a method for that.
    void noteItGoes(const void* controller);
    bool heardItGo(const void* controller) const { return went_ == controller; }
    void forgetWhoWent() { went_ = nullptr; }
    // And that it comes, the last that UIKit said it of.
    void noteItComes(const void* controller) { came_ = controller; }
    bool heardItCome(const void* controller) const { return came_ == controller; }
    void forgetWhoCame() { came_ = nullptr; }
    // What the guest asked to be sent a selector later, by
    // -performSelector:withObject:afterDelay:, and the cancelling of every one
    // of those still pending, which the teardown does before it gives the
    // guest's references back. A perform holds its target until it fires, and
    // a guest's -dealloc can give back its last reference to an object that
    // way -- a delayed -release. Left pending, it fired in the next session,
    // after the teardown had already given that reference back for the guest,
    // and the perform's own release then found the object gone. Cancelled, the
    // perform gives back the reference it held and the teardown the guest's,
    // once each. Bare pointers, asked about without a message before each
    // cancel: the target may be long gone by then.
    void noteDelayedPerform(const void* target);
    size_t cancelDelayedPerforms();
    // What a class answers a selector with before a category adds a method of
    // that name: its own or an inherited one, or null. See its definition.
    void* inheritedForCategory(const void* target, const void* sel) const;
private:
    std::unordered_set<const void*> appearing_;
    // ...and the ones sent -viewDidAppear: and nothing of a disappearance yet.
    std::unordered_set<const void*> appeared_;
    // Those of controllersAreMoved, and the last of noteItGoes.
    std::unordered_set<const void*> moved_;
    const void* went_ = nullptr;
    const void* came_ = nullptr;
    std::mutex delayed_mutex_;
    std::unordered_set<const void*> delayed_targets_;
    // A URL the guest itself is registered to handle, sent back to the guest's
    // own delegate instead of out to iOS. False when the scheme is somebody
    // else's, which leaves the open where it was going. See the definition.
    bool openURLInsideTheGuest(void* url);
    // Whether the guest's own Info.plist claims this URL's scheme.
    bool guestClaimsURL(void* url);
    // The guest's delegate told of a URL by whichever of the three callbacks it
    // has, on a turn of its own; false where it has none.
    bool tellGuestToOpen(void* url, void* from);
    bool told_delegate_orientation_ = false;
    std::string guestString(uint32_t addr) const;
    // Whether a C string the guest passed can be read to its NUL: mapped, and
    // with a NUL before the mapping ends. See the C string arguments in
    // msgSendBody and the invocation path.
    bool guestCStringIsWhole(uint32_t addr) const;
    // What the guest stored with -setObservationInfo: on an object whose
    // implementation is NSObject's, kept here rather than in Foundation's
    // process-wide table; see the arm in msgSendBody. Cleared with the session.
    std::unordered_map<const void*, uint32_t> guest_observation_info_;
    std::mutex observation_info_mutex_;
    // The sockets _CFSocketCreate made for a guest that asked for no
    // callbacks, each with the descriptor the libc bridge opened for it and a
    // reference of this side's. An entry goes at _CFSocketInvalidate, which
    // closes the descriptor through the libc bridge, or with the session.
    std::unordered_map<const void*, int> plain_sockets_;
    // How many bytes of literal are at `addr`, if what is there is a block the
    // guest built in a frame. Zero for everything else, which is what both
    // callers want: a literal nothing reuses needs no copy. See the definition.
    // `of_own_class` is the caller saying it was told the word is a block, as
    // _Block_copy is: a literal in a frame whose first word is a class of the
    // guest's own is then one too. See guestBytesClass.
    uint32_t stackBlockSize(uint32_t addr, bool of_own_class = false) const;

    // A protocol argument, once it is known which of the two things it is.
    //
    // The word a guest passes for a Protocol* is one of two entirely different
    // kinds of thing and they cannot be told apart by looking at what they
    // point to -- only by where the word itself came from. objc_getProtocol
    // here answers with an opaque token, so a protocol this side found is an
    // index and never an address; @protocol(Foo) compiles to the address of a
    // protocol_t the guest's own image carries, which the host runtime has
    // never registered and must never be handed one of. Protocol is held as
    // void* because objc/runtime.h is not included here.
    struct ProtocolArg {
        void* host = nullptr;  // a Protocol* the host runtime owns
        uint32_t guest = 0;    // a protocol_t at this guest address
        std::string name;
        explicit operator bool() const { return host || guest != 0; }
    };
    ProtocolArg readProtocolArg(uint32_t word) const;
    // The protocols a guest protocol_t incorporates, as the guest's own
    // addresses. Empty for anything that is not one.
    std::vector<uint32_t> guestProtocolList(uint32_t proto) const;
    // One of a guest protocol_t's four method lists, as the guest's own
    // {SEL name, const char* types} pairs. Not recursive: this is what
    // protocol_copyMethodDescriptionList reports.
    std::vector<std::pair<uint32_t, uint32_t>> guestProtocolMethods(
        uint32_t proto, bool required, bool instance) const;
    // One selector's description, searched the way libobjc searches for it:
    // this protocol's own list first, then the protocols it incorporates.
    bool guestProtocolMethod(uint32_t proto, const std::string& selector,
                             bool required, bool instance, uint32_t* name,
                             uint32_t* types, int depth) const;
    // Whether `proto` is, or incorporates, a protocol of this name.
    bool guestProtocolConforms(uint32_t proto, const std::string& want,
                               int depth) const;

    GuestMemory& memory_;
    const Loader& loader_;
    std::vector<void*> objects_;                      // handle index -> object
    // Beside objects_: whether handleFor took its two references for that
    // entry, which it does not for an opaque pointer, a pool, or anything
    // handed out while classes are being registered. See releaseHandles.
    std::vector<uint8_t> objects_retained_;
    // And whether the entry was made for the answer of a send whose name hands
    // over no reference: such an object the guest was shown, and every
    // reference it takes of one after that is in the ledger. Under
    // handles_mutex_. See noteShownResult.
    std::vector<uint8_t> objects_shown_;
    // What releaseHandles had not come to when its time ran out, to be given
    // back on later turns; null when there is none. The pointer is written
    // under guest_owed_mutex_, which is what a reaper holds when it tells it
    // of a death. See HandlesLeft in the bridge.
    struct HandlesLeft;
    HandlesLeft* handles_left_ = nullptr;
    double give_back_budget_ = 2.0;
    void noteLeftHandleDied(const void* obj);
    bool takeLeftTurn(double seconds, const char* why_let_go);
    void abandonHandlesLeft();
    // Entries whose two references are a turn's worth and not the session's,
    // as indices into objects_, under handles_mutex_: see
    // sweepTransientHandles. The set is the ones the sweep gave back, which
    // take theirs again if the object crosses again.
    std::vector<uint32_t> transient_handles_;
    // The objects whose last reference in the ledger was given back since the
    // last sweep, by address, under a lock of their own.
    std::mutex let_go_mutex_;
    std::vector<const void*> let_go_;
    std::atomic<bool> any_let_go_{false};
    std::unordered_set<uint32_t> transient_dropped_;
    std::atomic<uint64_t> transient_given_back_{0};
    // The ones of those the sweep gave back all but one reference of: objects
    // of a type that goes without emptying its entry, which the table lets go
    // of last and empties the entry for itself. The set is which entries, the
    // queue the order they are looked at in; both under handles_mutex_. See
    // sweepLastHeld.
    std::unordered_set<uint32_t> last_held_;
    std::deque<uint32_t> last_held_queue_;
    std::atomic<uint64_t> last_held_let_go_{0};
    // The instances of the guest's own classes this session made and has not
    // recycled, under heap_mutex_. See tearDownGuestInstances.
    std::unordered_set<const void*> guest_instances_;
    // Whether `obj` is one of them: made by this session, in the guest's
    // window, and not yet deallocated. Asked of an address whose isa no
    // longer names a class, so the answer cannot come from the object.
    bool isLiveGuestInstance(const void* obj) const {
        std::lock_guard<std::mutex> held(heap_mutex_);
        return guest_instances_.count(obj) != 0;
    }
    // IOS32_HOLDERS, for as long as the session is this one.
    void watchHolders(const char* name);
    uint64_t holders_watched_ = 0;
    // A view controller the guest has just allocated, which has to have been
    // initialised by UIKit before it is used. See noteFreshController.
    void noteFreshController(uint32_t word);
    std::unordered_map<void*, uint32_t> handles_;     // object -> handle
    // Held only across those two, never across a send or a guest call, so it is
    // a leaf: forgetHandle arrives on a framework's thread while guest code may
    // be running on another.
    mutable std::mutex handles_mutex_;
    // dispatch_once predicates, and the guards of function-local statics,
    // being run, and by which context (null for the main one); see the
    // dispatch_once bridge and waitForOnceRunner.
    std::unordered_map<uint32_t, const void*> once_runners_;
    std::mutex once_mutex_;
    // What a context that arrives at one of those finds. Free: nobody is
    // running it. Mine: this context is, and has come back to it from
    // inside. Again: a guest thread, put back to try the trap once more;
    // the answer is the bridge's to return as it stands. Waited: the main
    // context, which waited here until `running` said otherwise, the
    // session began to stop or ten seconds went by -- the caller looks
    // again at what the gate says.
    enum class OnceWait : uint8_t { Free, Mine, Again, Waited };
    OnceWait waitForOnceRunner(Interpreter& interpreter, uint32_t gate, const char* what,
                               const std::function<bool()>& running);
    uint64_t handles_outlived_ = 0;
    mutable uint64_t handles_used_after_ = 0;
    // Ledger entries a dying object's reaper dropped; see forgetHandle.
    uint64_t owed_when_gone_ = 0;
    // Runtime metadata the guest holds a pointer to: an Ivar, a Method, an
    // objc_property_t. None of these is an object, so handleFor cannot serve
    // them -- it retains what it is given, and `retain` on an ivar_t is a jump
    // through whatever the struct's first word happens to be. They get their
    // own tokens, tagged above the guest address space so that one can never
    // be mistaken for a pointer the guest could dereference; the guest only
    // ever hands them straight back to another runtime call.
    std::vector<const void*> opaques_;
    std::unordered_map<const void*, uint32_t> opaque_tokens_;
    // The tokens' pointers that were no object when the token was minted: an
    // AudioQueueRef, a Method, an xmlTextReaderPtr. messageable() vouches for
    // a host address without reading it, and objectFor answers a token with
    // its pointer, so these are the host addresses a guest's stray word can
    // name that are not objects. The bitmap is the question asked first, a
    // load with no lock, because it is asked of every host object there is;
    // see opaqueThatIsNoObject.
    mutable std::mutex opaque_plain_mutex_;
    std::unordered_set<const void*> opaque_plain_;
    std::atomic<uint64_t> opaque_plain_bits_[64] = {};
    std::vector<std::string> unimplemented_;
    // guest class_t address <-> the native class synthesised for it
    std::unordered_map<uint32_t, void*> guest_classes_;
    // Those classes by the low half of their own address, null for one that two
    // have; made of so many of guest_classes_. See classAnIsaWordNames.
    mutable std::mutex isa_words_mutex_;
    mutable std::unordered_map<uint32_t, void*> classes_by_low_half_;
    mutable size_t isa_words_of_ = 0;
    // A guest-readable class_t for a class this side owns. Swift reads a
    // class as memory rather than messaging it -- see guestShadowClass.
    std::unordered_map<const void*, uint32_t> shadow_classes_;
    // The same set the other way round, because a slot holding one has to be
    // recognisable as "a class this side owns" wherever a handle would have
    // been.
    std::unordered_set<uint32_t> shadow_addrs_;
    // A guest-readable head for a host object, for a guest that reads objects
    // as memory rather than messaging them. See guestShellFor.
    std::unordered_map<uint32_t, void*> shell_objects_;
    std::unordered_map<const void*, uint32_t> object_shells_;
    // Whether the guest carries a Swift runtime, decided once when the
    // imports are classified. It changes what a class bind writes.
    bool swift_present_ = false;
public:
    bool swiftPresent() const { return swift_present_; }
    // For m32run's probes only: answer as a bridge whose guest carries Swift.
    void assumeSwiftForProbe(bool on) { swift_present_ = on; }
    // For m32run's probes only: one class_t made as the class list's walk
    // makes it, and nothing else of that walk. See --relaunchorder.
    void* materialiseForProbe(uint32_t guest_class, const Image& img);
    // What a stand-in accelerometer reading sent at the host uptime `now`
    // says its time is, the session's readings having started at `started`.
    // Public for m32run --levelclock. See startLevelAccelerometer.
    static double levelReadingTimestamp(double now, double started);
    // And what it reads, for what IOS32_LEVELACCEL says.
    static std::array<double, 3> levelReading(const char* told);
private:
    // The same classes the other way round, so that a Class can be asked
    // whether this bridge made it. guestDealloc needs exactly that: a guest
    // -dealloc further up the chain must run, and a framework one must not.
    std::unordered_set<const void*> synthesised_classes_;
    // The properties a guest class declares by a name a class above it has too,
    // objc_property_t. An image may say so and class_addProperty refuses it, so
    // they are kept on classes of their own that are never registered: as many
    // as one name needs.
    std::unordered_map<const void*, std::vector<const void*>> properties_aside_;
    std::vector<void*> property_holders_;
    // ...and which guest class_t each one was made from. objectFor already
    // answers a guest class_t with the class synthesised for it; this is the
    // same fact the other way, so that a class handed back to the guest is the
    // address the guest knows it by. Swift needs that: it asks an object for
    // its class and then reads the metadata, and a handle is not one.
    std::unordered_map<const void*, uint32_t> synthesised_guest_;
    // The classes Swift made, and the guest metadata each one stands for.
    //
    // Swift dispatches through the object's first word without asking the
    // runtime: it compares the isa against the class it expects and, failing
    // that, loads a method out of the metadata's vtable. So an instance of one
    // of these has to carry the *guest's* class_t there, which is not what the
    // host's runtime wants in the same four bytes -- see swiftProxyFor.
    std::unordered_map<const void*, uint32_t> swift_classes_;
    // The stand-in the host is given for a guest Swift object, by the guest
    // address of the object it stands for, and back again.
    std::unordered_map<uint32_t, void*> swift_proxies_;
    std::unordered_map<const void*, uint32_t> swift_proxy_of_;
    // Whether there has ever been one, so that ledgered can answer for the
    // great majority of sessions without taking handles_mutex_.
    std::atomic<bool> any_swift_proxy_{false};
    // The guest class_t in the first word of the object each was made for,
    // and the ones an address had for objects that are gone. A block the guest
    // freed is given out again, and what lies in it then is another object:
    // see standInIsForAnother. An Ios32OpaqueSwiftObject has no such word,
    // since what it stands for is the address, whatever is there. Under
    // handles_mutex_, as the maps are.
    std::unordered_map<const void*, uint32_t> swift_proxy_isa_;
    std::unordered_map<uint32_t, std::vector<void*>> earlier_swift_proxies_;
    // By class_t: what swiftCounting found in its method lists.
    std::unordered_map<uint32_t, SwiftCounting> swift_counting_;
    std::mutex swift_counting_mutex_;
    bool standInIsForAnother(uint32_t word, const void* proxy) const;
    void putStandInAway(uint32_t word);
    // Which of the stand-ins are counted: those of instances laid out the
    // guest's way, whose map's reference is the guest's +alloc and whose
    // count is the object's own (see standInForFixedLayout); and whether
    // there has been one. Under handles_mutex_, as the maps are.
    std::unordered_set<const void*> counted_stand_ins_;
    std::atomic<bool> any_counted_stand_in_{false};
    // A counted stand-in out of the maps, as it is recycled: the guest block
    // it stood for, or 0. See recycleInstance.
    uint32_t forgetCountedStandIn(const void* proxy);
public:
    // Whether the guest's C++ was built by the compilers before clang -- gcc
    // 4.2 or llvm-gcc -- which lay a libstdc++ file stream out four bytes
    // shorter than clang does. See LibcBridge::fileStreamLayout.
    bool guestBuiltBeforeClang();
    // Whether the guest was built by a clang that addresses the ivars of a
    // class at constant offsets wherever it can see every class from it up to
    // NSObject (Xcode 11 and later); whether one of this side's classes is
    // laid out the guest's way for that reason; and the guest class_t its
    // instances are made around instead of in place, 0 where they are made
    // in place. See guestAllocWithZone.
    bool guestIvarsAtFixedOffsets();
    bool guestLayoutIsFixed(const void* cls);
    // Where in the guest's block of a Swift class's instance the ivars of the
    // guest's Objective-C classes above it end, which is where its own may
    // begin; 0 where there are none, and for a class whose own are at constant
    // offsets. A framework's are in the host's stand-in and take no room.
    uint32_t ivarsAboveSwiftClass(const void* cls);
    uint32_t fixedLayoutGuestClass(const void* cls);
    // Where in such an instance's guest block, or a Swift object's, an ivar
    // is, which is the guest's own offset for it; UINT32_MAX for any other.
    uint32_t fixedIvarOffset(const void* ivar) const {
        auto it = fixed_ivar_at_.find(ivar);
        return it == fixed_ivar_at_.end() ? UINT32_MAX : it->second;
    }
    // Whether an object of the guest's own answers -release itself; see
    // trampolineEntry.
    bool guestReleases(void* obj) const { return guestImp(obj, "release") != 0; }
    // Whether an object of the guest's own answers `name` with a method of
    // the guest's, rather than one it inherits from a framework class.
    bool guestImplements(void* obj, const char* name) const { return guestImp(obj, name) != 0; }
    // Each such view in `window` put where it lies on the glass, once the host
    // has turned to the other landscape.
    void settleViewsLeftUpright(void* window);
    // Whether tellControllerWhichWayUp found `controller` accepting
    // `orientation` and turned it there. Main thread only, as both are.
    bool controllerTurnedTo(const void* controller, long orientation) const {
        auto it = rotation_accepted_.find(controller);
        return it != rotation_accepted_.end() && it->second == orientation;
    }
    // A turn of the device after the launch, told to `controller`: where it
    // is turned from -- what it was turned to last, or what the guest was
    // told before this turn (`was`) for one never turned -- which is
    // -didRotateFromInterfaceOrientation:'s argument, and it is now turned to
    // `orientation`, as tellControllerWhichWayUp notes it. Main thread only.
    long noteControllerTurnedWithTheDevice(const void* controller, long was, long orientation) {
        auto it = rotation_accepted_.find(controller);
        const long from = it != rotation_accepted_.end() && it->second >= 1 && it->second <= 4
                              ? it->second : was;
        rotation_accepted_[controller] = orientation;
        one_controller_turned_ = true;
        rotation_told_.insert(controller);
        return from;
    }
    // `later` was given the view `earlier` has while it was in its window. A
    // turn made there was the earlier one's to be asked about and told of: the
    // later one counts as turned with it, and the host's window, following
    // some frames later, says nothing of it to that one either. Main thread
    // only.
    void aLaterControllerHasItsView(const void* earlier, const void* later) {
        const auto turned = rotation_accepted_.find(earlier);
        if (turned == rotation_accepted_.end()) return;
        const long to = turned->second;
        rotation_accepted_[later] = to;
        rotation_told_.insert(later);
        const auto there = turned_in_window_.find(earlier);
        if (there == turned_in_window_.end()) return;
        const long kept = there->second;
        turned_in_window_[later] = kept;
    }
    // How early `controller`'s view went into its window among those of other
    // controllers, the lowest first, or 0 where that is not known: see
    // GuestChrome.asTheyCame. One put in again while it is there keeps its
    // place, and one taken out has none. Main thread only.
    uint64_t whenAControllerCame(const void* controller) const {
        const auto it = controller_came_.find(controller);
        return it == controller_came_.end() ? 0 : it->second;
    }
    // The controller of `window`'s views that was the window's to UIKit of
    // before iOS 6: the first the guest put in, or where that is not known the
    // first as they lie; nil where no view in it is a controller's.
    void* firstControllerIn(void* window) const;
    void aViewIsTakenOut(void* view);
    // `controller` has just been given `view`, which may lie in a window already and may
    // have been another controller's until now: see itsWindowNeverHeardOf. Main thread only.
    void aControllerIsGivenAView(void* controller, void* view, bool anothers);
    // Whether the guest listens to the device's turns: it has begun the
    // device's orientation notifications and not ended them all, or it
    // observes UIDeviceOrientationDidChangeNotification.
    bool listensToTheDevice() const {
        return (device_orientation_begun_ > 0 && !device_orientation_ended_) ||
               device_orientation_observed_;
    }
    // The rotation callbacks for a controller the launcher has just made its
    // window's root, which is tellControllerWhichWayUp's telling and counted
    // with it: once a controller, whichever of the two comes first. The
    // other caller is the guest's own -view send, and a guest that hands its
    // controller a view with -setView: and puts that view into its window by
    // reference never makes it. See GuestChrome.adoptGuestRoots.
    void tellAdoptedRootWhichWayUp(void* controller) { tellControllerWhichWayUp(controller); }
    // The same telling made now, before this returns, for a controller whose
    // view the guest has just put into its window: UIKit of the day turned
    // that controller's view there and then, and tellControllerWhichWayUp
    // queues its turn for the next turn of the main queue, which is after
    // the launch callback. Once a controller still, whichever comes first: a
    // telling already queued is the one made, and the queued one then finds
    // it done. Everything that decides the telling is
    // tellControllerWhichWayUp's, and one it puts off -- a view not in a
    // window yet -- is made later as before. Main thread only. See
    // onGuestControllerViewInItsWindow.
    void tellControllerAsItsViewGoesIntoItsWindow(void* controller);
    // Writes down that the pages of `container` the last telling reached have heard of
    // the turn to `orientation`, and with `in_window` as their view went into the window.
    void notePagesTold(void* container, long orientation, bool in_window);
    // Whether `selector`, called of `controller` by this side with `to`, is one of a
    // turn's calls that the controller is not to hear: UIKit's own of a turn the
    // launcher tells (TurnTeller), or of the turn made there once more.
    // `args` are the message's arguments, each by its address.
    bool isKeptFromAController(const void* controller, const char* selector, void* const* args);
    TurnTeller& turnTeller() { return turn_teller_; }
    // The system version a guest built against an SDK before iOS 10 is told,
    // or null for the host's own; see systemVersionOverride.
    const char* eraSystemVersion();
    bool isSynthesisedClass(const void* cls) const {
        return synthesised_classes_.count(cls) != 0;
    }
    // The class of bytes in guest memory that are an object only to the
    // guest: their first word is the class_t of one of the guest's own
    // classes, or a cell the guest copied such a record into, and the class
    // has no ivars, so its methods read the bytes as the C struct they are. A
    // blocks runtime an app links into itself makes its literals this way.
    // Null for anything else, and with IOS32_GUEST_BYTES_SEND=0. See the
    // definition.
    const void* guestBytesClass(uint32_t addr) const;
    // The guest's own implementation of `sel` for such a class, as the
    // device's lookup finds it, or zero; `block` is the literal where the
    // implementation is one.
    uint32_t guestBytesImp(const void* cls, const void* sel, uint32_t* block);
    // Sends such bytes a message of at most one argument from this side and
    // waits for the answer: what objc_setProperty does with the value it is
    // given. False where the bytes are not such an object or the guest has no
    // method of its own for the selector.
    bool sendToGuestBytes(uint32_t addr, const char* name, uint32_t arg, uint32_t* out);
    static bool guestBytesSendWanted();
    // How many sends have entered a guest method on such bytes.
    uint64_t guestBytesSends() const { return guest_bytes_sends_; }
 private:
    uint64_t guest_bytes_sends_ = 0;
 public:
    // Whether this object is inside its own -dealloc right now.
    //
    // A framework that takes a weak reference to an object being deallocated
    // ends the process: libobjc's own "Cannot form weak reference to instance
    // ... It is possible that this object was over-released, or is in the
    // process of deallocation" is an _objc_fatal, not an exception, so nothing
    // this side can catch it. A guest that reconfigures its controls in a
    // view's -dealloc -- ordinary for 2011, when a UIControl's target was
    // unsafe_unretained and taking one cost nothing -- takes the launcher down
    // with it.
    //
    // A count and not a flag: -dealloc chains, and a guest class whose
    // superclass is also the guest's enters this twice for one object.
    bool deallocating(const void* obj) const {
        return obj && deallocating_.count(obj) != 0;
    }
    void enterDealloc(const void* obj) {
        if (obj) ++deallocating_[obj];
    }
    void leaveDealloc(const void* obj) {
        if (!obj) return;
        auto it = deallocating_.find(obj);
        if (it != deallocating_.end() && --it->second == 0) deallocating_.erase(it);
    }

    // An instance the guest allocated and nothing has initialised yet. Both
    // places that build one call this; see uninitialised_.
    // Whether the network trace still has room, asked from the trampoline
    // where the counter itself is not reachable.
    // The name the guest gives a server, built once from its own bundle.
    // Returned as an NSString the caller casts back: this header is read where
    // Foundation's types are not declared.
    void* guest_agent_ = nullptr;
    void* guestUserAgent();
    bool netSaidLessThan(unsigned n) { return net_said_ < n ? ++net_said_, true : false; }
    void noteUninitialised(const void* obj, const void* cls);
    // What the guest is owed on the way out, so an app that saves then can.
    void tellGuestItIsGoingAway();
    // The same for one that was left and is ended for it: see ios32/leaving.h.
    void tellGuestItWasLeft();
    bool guest_was_left_ = false;
    bool guest_told_of_the_end_ = false;
    // Whether an -addTarget: names an object that is inside its own -dealloc.
    bool weakTargetIsDying(uint32_t target_handle, void* control);
    // ...and dropped, for an object whose teardown has begun. See guestDealloc.
    void forgetUninitialised(const void* obj) {
        uninitialised_.erase(obj);
        only_allocated_.erase(obj);
    }
    // Whether a controller's host half is this bridge's initialiser, the guest
    // having sent none. UIKit asked such a controller for its orientation and
    // turned its view for no answer; see only_allocated_.
    bool onlyAllocated(const void* obj) const { return only_allocated_.count(obj) != 0; }
private:
    // Guest class name -> the Class registered for it. Needed because a second
    // app whose classes are named like the first's registers under numbered
    // names, so a global lookup by the guest's own name finds the other app's.
    std::unordered_map<std::string, void*> classes_by_guest_name_;
    // The class set this app is running on, held opaquely because its type is
    // private to the implementation. Owned by the process, not by the session:
    // see registerGuestClasses.
    void* class_realm_ = nullptr;
    // guest address of an object living in the image -> its native stand-in
    std::unordered_map<uint32_t, void*> image_objects_;
    // guest Block_literal -> the native block standing for it. Kept because a
    // block in a loop is one literal handed over again and again, and each one
    // costs a libffi closure and a copy of the literal. The wrapper is never
    // taken back out: whoever the guest gave the block to may still be holding
    // it. Which also bounds what the copies cost -- one per entry here, and a
    // whole session of a guest can make as few as four entries. See blockFor.
    std::unordered_map<uint32_t, void*> blocks_;
    // How many wrappers one call site has needed: the guest address of the
    // literal in the high half, its invoke in the low. Two live blocks from
    // one site each get their own -- see blockFor -- and this is what keeps
    // that from being unbounded for a site that hands one over every frame.
    std::unordered_map<uint64_t, uint32_t> block_wraps_;
    // What blockCopyForGuest has already moved onto the heap, by the guest
    // address of the literal it came from.
    //
    // A guest's own copy helper can be a *move*: it reads the captured
    // __block pointer out of the source, writes it into the copy, and stores
    // nil back into the source. So a literal copied twice comes out right the
    // first time and with a nil capture the second, and the guest then reads
    // that nil's fields. `spent` is what the source looked like once the
    // helper had finished with it, which is how the same spent literal is told
    // from a new one built at the same address.
    struct GuestBlockCopy {
        uint32_t copy = 0;
        uint32_t size = 0;
        std::vector<uint8_t> spent;
        // The literals in frames this one captured, which its copy helper
        // copied along with it. The source's own bytes name them only by
        // address, so they are what has to be unchanged as well.
        std::vector<uint32_t> nested;
        // The __block variables it captured, each as (the struct in the frame,
        // where the copy helper moved it). A frame builds its struct again at
        // the same address on the next call, and a fresh one forwards to
        // itself, so a struct that no longer forwards to the moved one is a
        // different variable.
        std::vector<std::pair<uint32_t, uint32_t>> byrefs;
    };
    std::unordered_map<uint32_t, GuestBlockCopy> block_copies_;
    // The heap copies this side made of the guest's blocks and has not given
    // back, by address: the size allocGuest was asked for and the literal it
    // was copied from, whose entry in block_copies_ goes with it. The count
    // itself is in the copy's flags, where the block runtime keeps it; this
    // is what says a word is one of ours to count at all. Under the bridge
    // lock. See block_counts.mm.
    struct CountedBlock {
        uint32_t size = 0;
        uint32_t literal = 0;
    };
    std::unordered_map<uint32_t, CountedBlock> counted_blocks_;
    // The same for the __block variables _Block_object_assign moved to the
    // heap: their size.
    std::unordered_map<uint32_t, uint32_t> counted_byrefs_;
    // Releases that arrived where nothing may be done about them at once --
    // on a framework's thread, from a host block, or where the guest could
    // not be entered to run a dispose helper -- in the order they arrived,
    // for runDeferredBlockReleases at the pump's safe point. `last` is a
    // block or variable already at nought whose helper and free are owed;
    // otherwise the entry is one release still to make. `swift` is an object
    // whose release a pool owed; see swift_counts.mm. Under its own lock,
    // which is the last one taken, so that any thread can add to it.
    struct DeferredBlockRelease {
        uint32_t addr = 0;
        bool byref = false;
        bool last = false;
        bool swift = false;
    };
    std::vector<DeferredBlockRelease> deferred_block_releases_;
    mutable std::mutex deferred_block_mutex_;
    std::atomic<bool> deferred_block_waiting_{false};
    // What IOS32_BLOCKDEBUG reports and m32run --blockcounts reads.
    struct GuestBlockCounts {
        uint64_t copies_made = 0, copies_freed = 0;
        uint64_t byrefs_moved = 0, byrefs_freed = 0;
        uint64_t disposals_run = 0, disposals_deferred = 0;
        uint64_t releases_refused = 0;
    };
    GuestBlockCounts block_counts_;
    // The wrappers scopedBlockFor has made, by the literal's address, its
    // invoke and descriptor, and the signature it is called with: one each,
    // its guest bytes the send's that handed it over last. Never freed, as
    // blocks_ is never: a framework's copy is what is let go of.
    std::map<std::tuple<uint32_t, uint32_t, uint32_t, std::string>, void*> scoped_wrappers_;
    // The last release's work: the dispose helper, or the byref's
    // byref_destroy, and the free. False where it had to wait for the pump
    // and was put on deferred_block_releases_.
    bool disposeGuestBlock(uint32_t copy, bool may_enter);
    bool destroyGuestByref(uint32_t heap, bool may_enter);
    void deferLastRelease(uint32_t addr, bool byref);
    // guest function address -> the closure standing for it. Code, so unlike a
    // block the address alone identifies it and the entry never goes stale.
    std::unordered_map<uint32_t, void*> functions_;
    // (class or metaclass, selector) -> the guest implementation. Populated
    // for every guest method, including ones no native trampoline could be
    // built for, because a guest-to-guest send never needs one.
    std::map<std::pair<const void*, const void*>, uint32_t> guest_imps_;
    // Entries an exchange took away because the method's body is no longer
    // the guest's: the runtime holds a framework's IMP there now. Kept so that
    // walking the guest's own method lists -- which an exchange does not
    // touch -- is not taken as the answer instead; see msgSendBody.
    std::set<std::pair<const void*, const void*>> guest_imps_withdrawn_;
    // Every selector that has ever been a key's in either of those two, on
    // any class: added to by each place that writes one, and never taken
    // from. A send asks the two maps about its selector for each class up
    // the receiver's chain, and nearly every send to a framework's object is
    // of a selector no guest method has -- so the selector is asked of this
    // first, once, and a no is the answer for the whole chain. It may hold a
    // selector whose entries have all gone since, which costs that selector
    // the walk it always made and nothing else.
    std::unordered_set<const void*> guest_imp_sels_;
    void noteGuestImpSelector(const void* sel) { guest_imp_sels_.insert(sel); }
    // Of those, the ones whose implementation is really a block, and the block
    // it is. imp_implementationWithBlock is how a library of this era installs
    // a method it composes at run time -- Realm gives every model class its
    // +className that way -- and a block IMP is entered differently from a
    // plain one: the literal takes the place of self and _cmd is not passed.
    // The trampoline path has always known that; the guest-to-guest branch did
    // not, and handed the block's invoke a class where its captures should be.
    std::map<std::pair<const void*, const void*>, uint32_t> guest_imp_blocks_;
    // Framework classes a guest category put methods on. Their instances are
    // ordinary native objects -- a UIView the guest made with UIKit's own
    // -init is not an instance of anything this bridge synthesised -- so the
    // rule that a guest method's receiver must have a guest address does not
    // hold for them. Without this the first `[view setGameFrame:]` on a plain
    // UIView is refused as belonging to a session that has ended.
    std::unordered_set<const void*> category_hosts_;
    // A hook's %orig, where what it displaced was a framework's method. The
    // key is the trap's own symbol; the value is the guest address of the
    // alias selector the displaced implementation was reinstalled under, and
    // whether a send of it goes through objc_msgSend_stret. See
    // _MSHookMessageEx, which is the only thing that fills this.
    std::unordered_map<std::string, std::pair<uint32_t, bool>> orig_send_;
    uint32_t orig_sends_ = 0;
    // A class strictly below `cls` with a guest implementation of `sel`, or
    // nullptr: where there is one, an IMP asked of `cls` is answered with the
    // send from `cls` rather than the send from the receiver. See
    // _class_getMethodImplementation. Read from guest_imps_ through an index
    // by selector, which is built again whenever guest_imps_ has changed size
    // since.
    const void* overriddenBelow(const void* cls, const void* sel);
    std::unordered_map<const void*, std::vector<const void*>> overrides_by_sel_;
    size_t overrides_indexed_ = SIZE_MAX;
    // How many of those answers this session has described; see there.
    int imp_from_said_ = 0;
    // Which framework method a trap was last answered as the IMP of.
    //
    // An IMP the guest asks for -- class_getMethodImplementation,
    // -methodForSelector: -- is answered with a trap when the method is a
    // framework's: the send trap, or one of the few that send from a class.
    // There is one of those for every method there is, so the address alone
    // does not say which method was meant. dladdr is asked about it straight
    // after by the code that asks at all -- a crash reporter naming a frame,
    // an SDK looking at where -[NSFileManager fileExistsAtPath:] lives -- and
    // on a device the address is inside the framework that implements the
    // method. So the question is remembered beside its answer, the last one
    // for each trap, and dladdr reads it. See frameworkDlInfo.
    struct ImpAsked {
        const void* cls = nullptr;
        const void* sel = nullptr;
    };
    std::map<uint32_t, ImpAsked> imp_asked_;
    void noteImpAsked(uint32_t answer, const void* cls, const void* sel);
    // What dladdr says of a trap: the image path as the guest's era spelled
    // it -- /System/Library/Frameworks/X.framework/X, /usr/lib/libY.dylib --
    // and the symbol. For a trap last answered as a method's IMP, the
    // framework the host's own implementation of that method is in and
    // "-[Class selector]"; for an import's trap otherwise, the library the
    // guest's own binary bound the symbol to and the C name. False when
    // neither can be said: a trap of this side's own making that stands for
    // nothing a framework has.
    bool frameworkDlInfo(uint32_t trap, std::string* fname, std::string* sname);
    // The guest's copy of a framework's path and a stand-in mach_header for
    // it, one of each per path for the session: dli_fname and dli_fbase. The
    // header is the seven words and no load commands -- the framework's code
    // is not in the guest's memory to describe.
    std::pair<uint32_t, uint32_t> frameworkImage(const std::string& path);
    std::map<std::string, std::pair<uint32_t, uint32_t>> framework_images_;
    uint32_t frameworkSymbolName(const std::string& name);
    std::map<std::string, uint32_t> framework_symbol_names_;
public:
    // A host image's path as an iOS device of the guest's era spelled it; ""
    // for a path that is no system image's. Static, for m32run --dladdr.
    static std::string eraImagePath(const char* host_path);
private:
    // The framework methods this session replaced, so that shutdown can put
    // them back. Guest classes are not here: a class this side synthesised
    // belongs to the app and nothing outside the guest ever sends to it.
    // The view a legacy animation block named for its transition, and how
    // many of them have been described. See the commitAnimations arm.
    void* anim_transition_view_ = nullptr;
    int anim_transition_said_ = 0;
    std::vector<std::pair<const void*, const void*>> host_hooks_;
    // A framework method a guest *category* displaced, and what it displaced.
    //
    // A tweak's %hook is recorded above; a plain category was not, on the
    // reading that "nothing outside the guest sends a selector the guest
    // invented". That is true of a selector the guest invented and false of
    // one it took over: a guest can write a category on UITabBar and one on
    // NSString, and both of those selectors are sent by UIKit, by Foundation
    // and by the next app in the same process. See shutdown.
    struct DisplacedMethod {
        const void* cls;  // the class or metaclass the method is on
        const void* sel;
        void* was;        // the implementation the category took over from
    };
    std::vector<DisplacedMethod> category_displaced_;
    // Every method_exchangeImplementations the guest made with a framework
    // class's Method on either side, in order, to be undone at shutdown. See
    // there.
    std::vector<std::pair<const void*, const void*>> host_exchanges_;
    // What each framework method answered with before this session first
    // touched it, by whichever of the ways above came first: a category, a
    // replacement, an exchange. The two lists above are undone one after the
    // other, exchanges and then categories, which is right while each method
    // was touched only one way. A guest whose networking library exchanges
    // -[NSURLSessionTask resume] with its own -af_resume and whose crash
    // reporter then replaces -resume over the exchanged one was put back
    // crossed: -resume left on the dead session's -af_resume, and the next
    // launch's -af_resume called itself until its stack ran out. Applied last
    // at shutdown, so a method ends the session where the session found it.
    std::vector<DisplacedMethod> session_before_;
    void noteBefore(const void* cls, const void* sel, void* was);
    // Records one, once: a relaunch re-aims the same trampoline and would
    // otherwise record its own closure as the thing to put back.
    void noteDisplaced(const void* cls, const void* sel, void* was);
    void* methodHolder(const void* method) const;
    // The method to change, or to read, where the guest changes `m`: see its definition.
    const void* methodOfTheClassAsked(const void* m, bool give);
    bool inGuestClassData(uint32_t addr) const;
    // Whether a guest address lies in a section of that name in any image.
    bool inGuestSection(uint32_t addr, const char* name) const;
 public:
    // The framework's own implementation a category took over, for a send to
    // this receiver -- found on the class the category was installed on, which
    // may be above the receiver's own. Null where nothing was displaced.
    void* displacedImplementation(const void* receiver, const char* selector) const;
    // The same, but only for a plain category's taking over of a method of
    // one of Foundation's value and collection classes -- an NSArray's
    // -firstObject, an NSString's -containsString:, NSTimer's block-taking
    // constructors. Those are the guest re-implementing an API the frameworks
    // already have, for an OS that lacked it, and the frameworks call them
    // from inside their own locks; see trampolineCall. Not an exchange, which
    // is a hook meant to see every caller. And a framework's private method,
    // one whose name starts with an underscore, on any class; and a class
    // method that takes a block, on any class.
    void* displacedFoundationMethod(const void* receiver, const char* selector) const;
    // Whether the method a metaclass has under a name takes a block; see the
    // implementation.
    static bool classMethodTakingABlock(const void* meta, const void* sel);
    // And a framework method of NSObject's own that the guest replaced --
    // class_replaceMethod, method_setImplementation -- and asked for the
    // original of: that original, under the alias it was moved to. NSObject
    // is every object in the process, the launcher's included, so a
    // replacement there would otherwise run guest code for the launcher's
    // every -init; see trampolineCall.
    void* displacedRootMethod(const void* receiver, const char* selector) const;
    // Whether a class of the guest's own is this object's class or one above
    // it -- or, for a class, the class itself or one above it. See the root
    // method arm of trampolineCall.
    bool belongsToTheGuest(const void* obj) const;
    // Whether this class is a managed object class with one of the guest's own
    // classes at or above it: Core Data allocates those, and the guest is given
    // a shell for each. See handleFor.
    bool managedObjectOfAGuestClass(const void* cls) const;
    // How much room a thread object the guest did not make is given, for
    // `cls` the class of one: the size of the largest thread class of the
    // guest's own, where the guest has one that keeps something in its
    // instances. 0 for every other class, and for a guest with no such
    // class. See handleFor. The two below are what it remembers between
    // asks: the answer, and how many classes of the guest's it was read from
    // -- SIZE_MAX for "read it again", which a class given an ivar or a new
    // superclass after it was made writes there.
    uint32_t plainThreadShellBytes(const void* cls) const;
    mutable uint32_t guest_thread_bytes_ = 0;
    mutable size_t guest_thread_classes_seen_ = SIZE_MAX;
    // The framework body an exchange of the guest's moved off a framework
    // class's method, for a receiver whose class holds it; null otherwise.
    // Whether a guest word is the trap the guest's _objc_msgForward (or its
    // _stret twin) is bound to -- zero for an app that imports neither.
    bool isForwardTrap(uint32_t word);
    // Whether a framework class from `from` up to `owner` defines `sel` itself.
    bool nearerClassDefines(const void* from, const void* owner, const void* sel) const;
    void* exchangedOriginal(const void* receiver, const void* sel) const;
    const char* exchangedName(const void* sel) const;
    const char* exchangedName(const char* name) const;

    // A method's types as the guest's runtime spells them: its own function's
    // where one stands as the method, else the framework's in the guest's
    // widths, with armv7's frame offsets. `cls` is the class the method was
    // found in. See guest_types.mm, as for all of these.
    std::string typesTheGuestReads(const void* method);
    std::string typesTheGuestReads(const void* cls, const void* sel, const void* method,
                                   const char* enc);
    // One type of a framework's with nothing to say whose it is: an ivar's.
    static std::string typeTheGuestReads(const char* type);
    // A property's attributes, and one's type, the same way.
    std::string attributesTheGuestReads(const void* property);
    static std::string propertyTypeTheGuestReads(const void* property, const std::string& type);
    // A method signature for the guest, its doubles and long longs marked,
    // and the types the guest makes one from turned into this side's.
    void* signatureTheGuestReads(void* signature, const void* cls, const void* sel);
    static std::string signatureTypesFrom(const std::string& guest);
    // How many bytes the guest is answered, and how many it passes.
    static uint32_t widthOfAnswer(void* signature);
    static uint32_t frameOfSignature(void* signature);
    // Sends an invocation as the method it names is declared, where the types
    // it was made with are of other widths; false where they are not, and
    // nothing was sent.
    static bool invokeAsDeclared(void* invocation, void* target);
    // The name a framework's body is sent under where an exchange put it on a
    // method of the guest's that is declared in other widths; null elsewhere.
    const std::string* exchangedBody(const void* cls, const void* sel) const;
 private:
    std::vector<std::string> guestTypesOf(const void* cls, const void* sel, const void* method,
                                          const char* enc);
    // What an exchange of two methods of other widths needs on either side.
    void standAsDeclared(void* method, const void* holder, const void* trampoline);
    void nameTheBody(void* method, const void* holder);
    static const char* bodyAlias(const void* holder, const void* sel, const void* body,
                                 const char* types);
    // A Method the guest exchanged -> the types, the name and the class its body had before the
    // guest's exchanges moved it there: the framework's, where the body is.
    struct BodyBefore { const char* types; const void* sel; const void* cls; };
    std::unordered_map<const void*, BodyBefore> body_before_;
    void noteTheBodiesMoved(const void* a, const void* class_of_a, const void* b, const void* class_of_b);
    void aliasWhereTheBodyWas(const void* method, const void* holder, const char* alias);
    uint32_t trapForAlias(const std::string& alias, const char* types);
    // (class, selector) -> the name exchangedBody answers.
    std::map<std::pair<const void*, const void*>, std::string> exchanged_bodies_;
    // The Methods standAsDeclared gave another trampoline: how many of
    // host_exchanges_ there were by then, the Method, and what it held. Put
    // back at shutdown before the exchange of that number is undone.
    struct Restood { size_t exchanges; const void* method; void* was; };
    std::vector<Restood> restood_;
    // Whether the line about Swift's runtime has been said. Once per session:
    // a library whose Swift half cannot run produces one of these per call
    // site otherwise, and the first one is the whole of the news.
    bool said_no_swift_runtime_ = false;
    // Class -> the +initialize the guest wrote for it. A guest with none is
    // spared the check on the message path.
    std::unordered_map<const void*, uint32_t> guest_initialisers_;
    // Classes whose chain has been walked already, so that asking costs one
    // lookup rather than a walk to the root on every message. Per session
    // rather than per class: the classes outlive a session and the globals
    // that method fills do not, so a relaunch runs every one of them again.
    std::unordered_set<const void*> initialised_;
    // Those last asked about, by their address: every message asks, and the
    // one before it was mostly to the same class.
    const void* initialised_lately_[64] = {};
    static size_t initialisedSlot(const void* cls) { return (uintptr_t(cls) >> 5) & 63; }
    // The classes whose +initialize is running, by their gate in
    // once_runners_ and under its lock, and how many there are.
    std::unordered_map<const void*, uint32_t> initialising_;
    std::atomic<uint32_t> classes_initialising_{0};
    // Instances +allocWithZone: has made and no initialiser of UIKit's has
    // touched. A view controller of this era did not have to call [super
    // init]: the object worked with every one of UIViewController's ivars
    // still zero, because -view only ever reached -loadView, which the
    // subclass wrote itself. Modern UIKit checks first and raises "missing its
    // initial trait collection populated during initialization" -- so a class
    // whose -init returns self without a super send is a view controller that
    // raises on its first message. See hostInitIfRaw, which is where the mark
    // is spent.
    //
    // By address, and the guest heap recycles addresses, so the class is asked
    // again at the point of use rather than trusted from the allocation: a
    // mark left on a freed object is inert on whatever is made there next.
    std::unordered_set<const void*> uninitialised_;
    uint32_t host_inits_ = 0;
    // Of those, the ones hostInitIfRaw has given the half they lacked, until
    // the guest sends an initialiser after all. What UIKit does with a
    // controller that was only allocated is not what it does with one that was
    // initialised: on an iPhone 5 (tools/devprobe's fw.turned.raw.*) it asks
    // the first once, whatever the answer, and turns neither its view nor the
    // navigation controller it is the page of. A game that draws its landscape
    // itself counts on that.
    std::unordered_set<const void*> only_allocated_;
    // Objects inside their own -dealloc, by how many frames of the chain are
    // in it. See deallocating().
    std::unordered_map<const void*, uint32_t> deallocating_;
    uint32_t weak_refused_ = 0;
    std::unordered_map<std::string, uint32_t> guest_selectors_;
    std::unordered_map<std::string, uint32_t> guest_cstrings_;
    // guestStringEncodings's array, made once per session.
    uint32_t string_encodings_ = 0;
    // method_getDescription's cells: a selector and its types, one per
    // distinct pair, kept for the session as libobjc's are for the class.
    std::unordered_map<std::string, uint32_t> method_descriptions_;
    // NSData -> where its bytes live on the guest side, and how many. One per
    // object rather than one per call: the guest keeps the address across
    // frames, so a fresh copy each time would leave every earlier pointer
    // pointing at a stale duplicate.
    struct GuestBuffer {
        uint32_t addr;
        uint32_t size;
    };
    std::unordered_map<const void*, GuestBuffer> guest_buffers_;
    // The same of a CFData whose bytes CFDataGetBytePtr answered.
    std::unordered_map<const void*, GuestBuffer> cfdata_mirrors_;
    // Selectors already reported as handing the guest an unreadable pointer.
    std::set<std::string> opaque_pointers_;
    // The synthesised ivars that hold an object handle. See holdsObject().
    std::unordered_set<const void*> object_ivars_;
    // The guest's own type encoding for each such ivar, by Ivar: the class
    // carries an opaque one. See materialiseClass and _ivar_getTypeEncoding.
    std::unordered_map<const void*, std::string> ivar_guest_types_;
    // The ivars a guest gave a class of its own making with class_addIvar,
    // registered opaque, waiting for objc_registerClassPair: an Ivar is not
    // to be kept before then, since each class_addIvar remakes the list. See
    // the _class_addIvar arm.
    struct RunTimeIvar {
        std::string name;
        std::string type;
        bool object;
    };
    std::unordered_map<const void*, std::vector<RunTimeIvar>> run_time_ivars_;
    // setValue:forUndefinedKey: and valueForUndefinedKey: put on a class with
    // an object ivar the runtime cannot read, unless it answers them already.
    void addUndefinedKeyFallback(void* cls);
    uint32_t ivars_relocated_ = 0;
    uint32_t constant_strings_ = 0;
    std::vector<std::string> unregistered_;
    uint64_t messages_ = 0;
    // How long the guest may execute without sending a message or making a GL
    // call before the watch says where it is. Long enough that a decode or a
    // load between two bridge calls does not trip it, short enough to be seen.
    static constexpr double kSpinWatchAfter = 8.0;
    // The guest pc of the most recent import trap. The spin watch reports it
    // because a guest looping on a framework's thread has no GuestThread in the
    // list to read a pc from, and the last place it asked for anything is the
    // closest thing to an address.
    std::atomic<uint32_t> last_trap_pc_{0};
    std::atomic<uint32_t> last_trap_import_{0};
    // How many import traps have come through dispatch, on any thread. The
    // stall watch reads it beside the step counts, because those are only
    // added to where a slice or a call ends and a guest loop that traps every
    // few instructions ends neither: it ran for thirty-nine seconds inside one
    // call with both counts standing still, and was called blocked.
    //
    // Written with a load and a store rather than an atomic add. It sits on
    // the line the two stores above already dirty at every trap, and all that
    // is ever asked of it is whether it moved; two threads that land on one
    // value have still moved it. The traps an interpreter answers in its own
    // loop are not in it -- those are capped (kFastTrapRun) and the one that
    // ends a run of them is.
    std::atomic<uint64_t> trap_seq_{0};
    // The same pair for the main context alone. The two above are the last
    // trap *anybody* took, which is whichever guest thread ran most recently
    // and is almost never the one a stall report is about: the turn holder is
    // the main context, and its position is the one thing the report could not
    // state. One report named _pthread_mutex_unlock, then
    // __Unwind_SjLj_Unregister, then _semaphore_wait on three samples of the
    // same wedged launch -- three different worker threads, none of them the
    // context that was holding everything up.
    std::atomic<uint32_t> main_trap_pc_{0};
    std::atomic<uint32_t> main_trap_import_{0};
    // ...and its frame pointer, so the report can name the whole call the
    // main context is standing in and not only the trap at the end of it.
    std::atomic<uint32_t> main_trap_fp_{0};
    // ...and how many traps it has taken, which is trap_seq_ for the main
    // context alone and what the stall watch's verdict is made of. The
    // watch speaks when the main thread has not come back to its run loop,
    // and "looping" or "blocked" is a statement about that thread: judged by
    // every thread's traps, a main thread standing in a framework's wait
    // while a streaming thread of the guest's polled two hundred thousand
    // times a second was reported as "5,167,678 traps ... so it is looping".
    // Written the way trap_seq_ is, beside the three stores above.
    std::atomic<uint64_t> main_trap_seq_{0};
    // What the guest has been sending, counted by selector.
    //
    // The spin watch can say the guest is executing and not drawing, and name
    // the import it last trapped on -- but _objc_msgSend is every message, so
    // the name settles nothing. What a reader needs is which messages, and
    // there is no other record of them: the per-call tracing only prints the
    // ones that reach a guest class. Written under the bridge section, which is
    // already held on the path that fills it.
    //
    // Keyed by the receiver's class and the selector's name as the runtime
    // holds them -- two pointers, both the process's for as long as the
    // session is -- and turned into words only when a report reads them. A
    // string built and hashed on every send was most of what this cost: a
    // guest's search threads can spend more time naming their sends here than
    // making them. The class is null for a receiver whose class is not one the
    // runtime knows, which reads as the selector alone.
    struct SendKey {
        const void* cls = nullptr;
        const char* sel = nullptr;
        bool operator==(const SendKey& o) const { return cls == o.cls && sel == o.sel; }
    };
    struct SendKeyHash {
        size_t operator()(const SendKey& k) const {
            return std::hash<const void*>()(k.cls) * 31 + std::hash<const void*>()(k.sel);
        }
    };
    std::unordered_map<SendKey, uint64_t, SendKeyHash> selector_counts_;
    // "Class selector", or the selector alone; see SendKey.
    std::string sendName(const SendKey& k) const;
    // The last few sends, newest last, for the fault report. A histogram says
    // what a stuck guest is doing; a fault wants the other question -- what it
    // had just been told. A guest can die in swift_dynamicCastClass with the
    // word 1 where an object should be, and nothing in the log then says
    // which send had answered with it.
    static constexpr size_t kRecentSends = 12;
    SendKey recent_sends_[kRecentSends];
    size_t recent_send_at_ = 0;
    // Outbound message trace, bounded so the render loop cannot drown it.
    // IOS32_TRACE raises the bound when the interesting part is further in
    // than three thousand messages -- which it is, once the app is running.
    static constexpr uint64_t kOutboundTraceLimit = 3000;
    uint64_t trace_out_ = 0;
    // Network lines are counted apart from the trace, because they are wanted
    // at the end of a launch and the trace budget is gone long before that.
    uint64_t net_said_ = 0;
    // How often the guest has started a song the frameworks play for it. See
    // the count in msgSend for why the sample counters cannot see these.
    uint64_t player_starts_ = 0;

    void* materialiseClass(uint32_t guest_class, const Image& img, int depth);
    // Attaches every category the guest defines, once its classes exist.
    //
    // A category is a method list and the name of the class it belongs on, and
    // that class may be one of the guest's own or one the host already owns --
    // `UIView (GameSupport)` is as legitimate as `GameLayer (Positions)`,
    // and one app sends both. Nothing here reads guest memory the class path
    // does not already read; what is new is that the target is looked up rather
    // than built, which is why the whole list waits until every class stands.
    // Returns how many categories were attached.
    int attachGuestCategories(const Image& img);
    // `category` asks for the runtime's category semantics rather than a fresh
    // class's: the method displaces whatever the class had for that selector,
    // and the class itself -- which by then carries its own methods -- is where
    // the encoding is looked for.
    int addGuestMethods(void* cls, uint32_t method_list, bool class_methods,
                        bool category = false);
    // One method, arriving after its class is built, because the guest asked
    // the runtime for it rather than compiling it into a list. Whether it was
    // installed.
    // `block` is a guest Block_literal when the IMP came from
    // imp_implementationWithBlock, and zero for an ordinary function. The two
    // are called differently -- see impBlockFor.
    // `replace` is class_replaceMethod rather than class_addMethod: the class
    // is allowed to have the selector already and the new implementation wins.
    // A tweak's hook needs it (the framework method it hooks is exactly the
    // case class_addMethod refuses) and so do -setImplementation and
    // class_replaceMethod itself; class_addMethod keeps its own semantics.
    bool addGuestMethod(void* cls, const char* name, const std::string& enc,
                        uint32_t imp, uint32_t block = 0, bool replace = false);

    // Whether a method with this type encoding returns through a hidden first
    // argument -- that is, whether its send goes to objc_msgSend_stret.
    static bool encodingReturnsStret(const std::string& enc);

    // What a swizzler's "call the original" has to branch to, worked out
    // while the original is still installed. `through` names which of the two
    // answers it is, for a log line. See the definition.
    uint32_t displacedImplementation(void* cls, const void* sel, const char* name,
                                     const char** through);

    // An IMP standing for a guest block, minted by imp_implementationWithBlock
    // and resolved back at class_addMethod. Zero for anything else.
    uint32_t impBlockFor(uint32_t imp) const;

    // A guest Block_literal's `invoke`, which is its fourth word.
    uint32_t blockInvokeOf(uint32_t block) const;

    // The properties a guest class_ro_t declares, onto the host stand-in:
    // what a model layer asks the runtime for when it builds a schema.
    void addGuestProperties(void* cls, uint32_t ro);
    // One guest property_list_t onto a class, the half of the above that a
    // category's instanceProperties needs too. Answers how many were added.
    int addGuestPropertyList(void* cls, uint32_t list, bool from_category = false);
    // A property of `cls` by its name, objc_property_t, as the guest's runtime
    // finds it: the class's own before the one above it. See properties_aside_.
    const void* propertyOf(const void* cls, const char* name) const;
    // Those the class itself declares, without the ones above it.
    std::vector<const void*> propertiesOf(const void* cls) const;

    // The protocols a guest class_ro_t adopts, onto the host stand-in, so
    // that conformsToProtocol: has something to answer out of.
    void addGuestProtocols(void* cls, uint32_t ro);
    // See guestProtocolSignature.
    void collectProtocolSignatures(void* cls, uint32_t proto, int depth);
    // Runs whatever of a class's chain still owes its +initialize, superclass
    // first, at the moment the class is first used.
    void initialiseGuestClass(void* cls);
    uint32_t guestInitialiserFor(const void* cls) const;
    bool waitsForClassInitialiser(Interpreter& interpreter, uint32_t receiver);

    // A guest selector pointer, resolved once. Every message send used to
    // build a std::string from guest memory a byte at a time, register the
    // selector, and then compare the name against a dozen special cases -- for
    // more than a million sends a minute. The pointer is stable, so all of that
    // is done once and the hot path becomes a hash lookup and a bit test.
    struct CachedSel {
        // objc/runtime.h is not included here -- this header is used from plain
        // C++ too -- so the selector is held opaquely.
        void* sel = nullptr;
        const char* name = "";
        enum : uint32_t {
            kDealloc = 1u << 0,
            kAllocWithZone = 1u << 1,
            kFastEnum = 1u << 2,
            kVariadicCollection = 1u << 3,
            kFormat = 1u << 4,
            kScreenGeometry = 1u << 5,
            kRenderbufferStorage = 1u << 6,
            kLocationInView = 1u << 7, kScreenScale = 1u << 8,
            kVariadicFormat = 1u << 9,
            kSystemVersion = 1u << 10,
            kCountedCollection = 1u << 11,
            kControllerView = 1u << 12,
            kStartRunning = 1u << 13,
            kValueBytesIn = 1u << 14,
            kValueBytesOut = 1u << 15,
            kVariadicButtons = 1u << 16,
            // +new and -init, the two spellings of "build me an empty one",
            // which AVAudioPlayer no longer answers. A flag and not a strcmp
            // because -init is on the path of every object the guest makes.
            kBareInit = 1u << 17,
            // -[EAGLContext presentRenderbuffer:], which every guest of this
            // era ends a frame with and which both backends answer -- the
            // real one under OpenGL ES and Ios32MetalContext's under Metal.
            // It is the only frame boundary this side can see that means the
            // same thing on both, so it is where the frame counter is.
            kPresent = 1u << 18,
            // What a guest asks a CADisplayLink to run at. Two spellings, one
            // deprecated and still what an app of 2012 writes.
            kDisplayRate = 1u << 19,
            // +[CADisplayLink displayLinkWithTarget:selector:], which is where
            // the selector a frame arrives on is named. See displayTick_.
            kDisplayLinkMake = 1u << 20,
            // A guest asking CoreMotion to start sending it readings, in any
            // of its four spellings. Taken here for the same reason
            // kStartRunning is: the teardown has to stop it, and by then the
            // guest that owns the manager is gone. See motion_work_.
            kStartMotion = 1u << 21,
            // -setDelegate:, which is how a guest hands itself to a framework
            // singleton it did not make and cannot outlive. See
            // singleton_delegates_.
            kSetsDelegate = 1u << 22,
            // -interfaceOrientation, which an app of this era asks before it
            // compensates for the way it was drawn. See capture_lo_.
            kInterfaceOrientation = 1u << 24,
            // A guest dressing a bar or what sits on it -- a background
            // picture, a tint, a style, an item -- which the launcher has to
            // say again in this year's terms after the guest has said it. See
            // settleGuestChrome.
            kBarLook = 1u << 25,
            // Whether any of msgSend's block of special cases could want this
            // selector at all. The block is about forty of them and a send
            // that matches none used to run every strcmp in it -- 76 ns of a
            // send, measured against a guest's own 2,750 selector names,
            // for a question whose answer is the same every time the same
            // selector comes back. Set here for a name any of them tests for,
            // and for any selector that already carries a flag, since some of
            // the block's arms are keyed on those. Nearly every send has it
            // clear and skips the block whole.
            kSpecialCase = 1u << 23,
            // What the selector's name promises about the reference it
            // answers with: one the caller owns (the alloc, copy, mutableCopy
            // and new families), or one that takes the place of the receiver
            // it consumed (init). See selectorFamily and msgSend, which is
            // where the guest's ledger is told. Not special cases -- set after
            // kSpecialCase is decided, so a send of -init does not walk the
            // block for them.
            kOwnsResult = 1u << 26,
            kInitFamily = 1u << 27,
            // +alloc and +allocWithZone: themselves, for the one class whose
            // instances the era could change after making them; see
            // msgSendBody. Set after kSpecialCase, like the two above, so
            // that an alloc does not walk the block.
            kAllocCall = 1u << 28,
            // -[UIScreenMode size]: the screen's pixels, from the same fiction
            // as its bounds and scale.
            kScreenModeSize = 1u << 29,
            // -frame and -setFrame:, which a guest window carrying the
            // launcher's fitting turn answers in the guest's own screen; see
            // msgSendBody.
            kWindowFrame = 1u << 30,
            // An answer the guest is told in its own terms: a directory's
            // listing in the order an iPhone OS volume gave it, a bundle's
            // path under the guest's short link, a file URL's string as the
            // guest's era spelled it. See retellsResult. Not a special case.
            kRetoldResult = 1u << 31,
        };
        uint32_t flags = 0;
        // A second word of the same kind, for what the sends past the block
        // of special cases ask of the name: `flags` is full. Nothing here
        // sets kSpecialCase, so a selector that carries one of these does not
        // walk that block for it.
        enum : uint32_t {
            // Whether any arm of msgSendBody past the block could want this
            // selector by its name: the guest bundle's answers, the network
            // lines, a player's start, the collection and format arms, the
            // perform family, a run loop's turn. About sixty arms tested the
            // name with strcmp on every send, each for a question whose
            // answer is the selector's. See msgSendLateName, and
            // check_no_send_compares_names_past_the_gate, which reads the
            // arms back out of the source as check_msgsend_gate does.
            kLateCase = 1u << 0,
            // -retain, -release, -autorelease, -dealloc and -drain: the five
            // the guest's ledger is asked about. Apart from kLateCase so that
            // a retain does not walk the late arms, and ahead of the ledger's
            // own lookup so that no other send makes it.
            kCountsReference = 1u << 1,
            // The selector's own name is on one of the lists sendWidths
            // reads: a real double or a real long long, taken or answered,
            // or a pointer to a real double taken. Clear, and with no
            // exchange made, the five lookups are not.
            kNamedWidths = 1u << 2,
            // A name plainContainerSend may answer: a question put to a
            // collection about one of its members or keys, by the word. See
            // it. A bit of its own, and not kLateCase, because the answer is
            // wanted for -objectAtIndex: and -objectForKey:, which are most
            // of what a guest sends a collection and walk no other arm.
            kPlainContainerAsk = 1u << 3,
            // -integerValue and -scanInteger:, which a host NSString and a
            // host NSScanner answer as their 32-bit selves did, -intValue and
            // -scanInt:. See msgSendBody, before the method is looked up.
            kGuestNSInteger = 1u << 4,
            // A name pasteboardSend lists: a send that reads what is on a
            // pasteboard, or writes to it, which the general pasteboard's
            // paste prompt is about. See noteGuestPasteboardSend; a bit of
            // its own so that -string and -image, which a guest sends to
            // much besides a pasteboard, are asked about a class only here.
            kPasteboardSend = 1u << 5,
            // A name with a file's path or URL among its arguments, or one of
            // the four that standardise the path they are sent to. See
            // foldPathArguments.
            kTakesPath = 1u << 6,
            // A name whose last declared argument begins a list of objects
            // that ends at nil, which its encoding does not say. See
            // nilTerminatedName.
            kNilTerminated = 1u << 7,
            // A name that starts a thread, or hands a queue what it runs on one. See
            // noteAStartByAThread.
            kStartsAThread = 1u << 8,
        };
        uint32_t more = 0;
        // Where the format string sits among the arguments of a
        // kVariadicFormat selector, self and _cmd not counted.
        uint8_t format_arg = 0;
    };
