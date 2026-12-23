import ImageIO
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct LauncherView: View {
    @StateObject private var model = LauncherModel()
    /// The app the menu or a delete badge has asked to delete, held until it
    /// is confirmed. A bundle a person copied over USB is not something to
    /// lose to a stray thumb.
    @State private var deleting: Ios32AppEntry?
    /// The app a long press has asked to convert again, held for the same
    /// reason and one more: this one is not irreversible but it is
    /// long, and it throws away a working image on its way to building a new
    /// one. See reconvert.
    @State private var reconverting: Ios32AppEntry?
    /// Whether the file picker the 追加 button opens is up.
    @State private var picking = false
    /// Whether the grid is being edited: the edit mode the navigation stack's
    /// content and its bar are handed, which 編集 and a hold on an icon set
    /// and 完了, a tap on no app and leaving for 設定 end. See
    /// editModeWithoutAnimation for why it is held here and not left to the
    /// stack.
    @State private var editMode: EditMode = .inactive
    /// Which tab is showing, held so that leaving the grid for 設定 can end
    /// its editing. See the .onChange on the TabView.
    @State private var tab: LauncherTab = .apps

    var body: some View {
        TabView(selection: $tab) {
            apps
                .tabItem { Label("アプリ", systemImage: "square.grid.2x2") }
                .tag(LauncherTab.apps)
            settings
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(LauncherTab.settings)
        }
        // Everything from here down is on the TabView rather than inside a
        // tab, and has to stay there. A modifier put on a tab's own content
        // only exists while that tab is the selected one -- SwiftUI does not
        // build the other -- so an .onOpenURL in the list would stop answering
        // the moment someone left it open on 設定, and an .onAppear would fire
        // again every time they came back to it. autolaunchIfRequested is the
        // one that would notice: it starts the queue over.
        //
        // Leaving the grid for 設定 ends its editing, so the grid is not being
        // edited when it is come back to. It was: the edit mode is this view's
        // state and outlives the tab, and the icons were still shaking with
        // their badges on. The value 完了 sets, through the same binding, so
        // the bar is handed it with no animation.
        .onChange(of: tab) { now in
            if now != .apps { editModeWithoutAnimation.wrappedValue = .inactive }
        }
        .onAppear {
            model.refresh()
            model.glDiffIfRequested()
            model.autolaunchIfRequested()
        }
        // An .ipa opened anywhere on the system -- the Files app, a share
        // sheet, AirDrop -- arrives here, whether the app was already running
        // or was launched to receive it. See Info-ios32.plist for what the app
        // says it can open.
        .onOpenURL { url in model.install(url) }
        // Adding an app means leaving for the Files app and coming back, and
        // this view never disappears while that happens -- so onAppear does
        // not fire a second time and becoming active again is the only moment
        // that says a person may have just copied something in.
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in model.refresh() }
        // Opening or closing an iPhone Duo moves the scene to the other
        // display, and the only thing that says so is the room this is given
        // changing shape. The switch under 画面サイズ depends on which display
        // it is -- see LauncherModel.onTabletScreen.
        .background {
            GeometryReader { room in
                Color.clear
                    .onAppear { model.noteScreen() }
                    .onChange(of: room.size) { _ in model.noteScreen() }
            }
        }
        .overlay {
            // The guest owns the screen once it is up -- but only the part of
            // it the guest's own window covers. A 320x480 picture on a modern
            // display leaves letterbox on every side, and through that gap the
            // list and its title were plainly visible behind the game. Filling
            // it is what a launcher that is no longer the thing on screen
            // should be doing.
            //
            // On the TabView rather than inside it for exactly that reason:
            // the tab bar is the widest thing the launcher draws and it sits
            // across the bottom letterbox, which is where a landscape guest's
            // own controls are. Covering the tabs is the point, so this cannot
            // move inside a tab -- and the bar is hidden as well, below,
            // because a covered bar is still a bar that answers taps.
            //
            // Up before the guest is, rather than with it: the transition has
            // to be over before Ios32Runtime's launch: takes the main thread
            // (see LauncherModel.launch), so for the whole length of a boot
            // this is the only thing on the screen. It is what the app's splash
            // and the launch spinner arrive on.
            //
            // Black, whichever appearance the phone is in. It was the
            // system's background for a while, and then the picture's own edge
            // colours carried outwards, and both of those were the same idea:
            // make the margin look like something rather than like nothing.
            // What a margin is, though, is the part of the display the app was
            // never drawn for, and the honest answer to that is to show
            // nothing there -- the picture's edge is then the picture's edge
            // and not a guess continued past it.
            //
            // Nothing here forces an appearance -- a .preferredColorScheme
            // (.dark) used to be pinned on for the length of a session,
            // because over a black margin a dark clock is a clock nobody can
            // read. The status bar sits in the top inset, which is now a part
            // of the screen no guest is given, and it matches the phone by
            // itself.
            //
            // What that appearance must not reach is the guest. An app of 2011
            // predates dark mode entirely and its unstyled controls take their
            // ink from the window they are in: the scene's appearance reaches
            // the guest's own window, and one in dark can draw a guest's text
            // in white on cream paper. It is pinned light where the window is
            // adopted -- see ObjCBridge::adoptWindow, which is now the only
            // thing between a phone in dark mode and an invisible UILabel.
            //
            // A guest whose own edge is black has no visible boundary, and
            // there is no border here to give it one: a news strip or a
            // scoreboard that is black runs into the margin. Nothing out there
            // is touchable and the way out is in the strip above it, so what is
            // lost is an outline rather than anything to aim at -- and drawing
            // a frame around every guest forever to supply it is the larger
            // change.
            // Inside a reader because the way it arrives has an origin now.
            // The icon's rectangle is measured in the window's coordinates and
            // SwiftUI wants an anchor as a fraction of the view being scaled,
            // so one of the two has to be put in the other's terms, and this is
            // the only place both are known. The reader is what ignores the
            // safe area, so what it measures is the whole of the glass and the
            // black still reaches over the tab bar.
            //
            // Except the column of a vertical bar, or the band across the top,
            // the way out is an item of (WayOutInTheBar): the black stops at
            // the safe area's edge there, the column or the band is the
            // system's to draw, the item in it over the black the content
            // under the bars is there (WayOutBarItem). See GuestBackdrop.
            GuestBackdrop(controls: GuestChromeWindow.shared.controls, running: model.running != nil) {
                backdrop(model.openedFrom, in: $0)
            }
        }
        // A game gets the screen to itself. The home indicator sits across the
        // bottom of a landscape guest's picture, and the swipe that dismisses
        // it is the same upward stroke these games use for play -- so the
        // indicator goes away and the edge gestures ask twice.
        .persistentSystemOverlays(model.running != nil ? .hidden : .automatic)
        .defersSystemGestures(on: model.running != nil ? .all : [])
        .guestChrome(model: model)
        .alert(model.message?.title ?? "",
               isPresented: Binding(get: { model.message != nil },
                                    set: { if !$0 { model.message = nil } })) {
            Button("OK", role: .cancel) { model.message = nil }
        } message: {
            Text(model.message?.message ?? "")
        }
        // Named rather than "このアプリ": every way in is a small control
        // on an icon, and which app it was is the thing worth repeating back
        // before anything irreversible happens.
        //
        // An alert and not a confirmation dialog. A confirmation dialog with
        // nothing to point at comes up on iOS 26 and later as a narrow panel
        // that leaves its cancel button out, a tap outside it being the only
        // way back; an alert is as wide as the question needs and shows
        // キャンセル, last and bold, as the quit question's does.
        .alert(deleting.map { "「%@」を削除しますか？".localised($0.title) } ?? "",
               isPresented: Binding(get: { deleting != nil },
                                    set: { if !$0 { deleting = nil } })) {
            if let app = deleting {
                Button("アプリ本体のみ削除", role: .destructive) {
                    model.remove(app, .appOnly)
                    deleting = nil
                }
                // Missing rather than disabled for a bundle that shadows
                // another: the data under that identifier is the other copy's,
                // so there is no "everything" this bundle could be asked
                // about. See ownsItsData.
                if model.ownsItsData(app) {
                    Button("すべて削除", role: .destructive) {
                        model.remove(app, .everything)
                        deleting = nil
                    }
                }
            }
            Button("キャンセル", role: .cancel) { deleting = nil }
        } message: {
            Text(deleting.map(explainDelete) ?? "")
        }
    }

    /// How the black behind a guest arrives, and leaves the same way.
    ///
    /// From the side when there is nothing to come out of, which is an app
    /// the harness started or one whose icon was never laid out: the screen
    /// comes in from the right, the way every list on this phone works.
    ///
    /// Out of the icon when there is one. It is the same rectangle the guest's
    /// own windows are scaled about -- see GuestTransition.shrunk -- measured
    /// in the same window, and the two have to agree to the point or the black
    /// and the app it is behind grow out of two different places. Scaled by the
    /// icon's width and not its height for the reason written there, and faded
    /// for the reason written there as well.
    ///
    /// `room` is this view's own rectangle in the same coordinates, which is
    /// what turns a rectangle on the glass into the fraction of itself SwiftUI
    /// takes an anchor as.
    private func backdrop(_ icon: CGRect?, in room: CGRect) -> AnyTransition {
        guard let icon, icon.width > 0, room.width > 0, room.height > 0 else {
            return .move(edge: .trailing)
        }
        return .scale(scale: icon.width / room.width,
                      anchor: UnitPoint(x: (icon.midX - room.minX) / room.width,
                                        y: (icon.midY - room.minY) / room.height))
            .combined(with: .opacity)
    }

    /// What the two answers actually do.
    ///
    /// Spelt out because the difference between them is the whole question and
    /// no button name carries it: one leaves an app that can be put back
    /// exactly as it was, and the other takes years of save files that no
    /// service has held a copy of since about 2014.
    private func explainDelete(_ app: Ios32AppEntry) -> String {
        guard model.ownsItsData(app) else {
            return ("アプリ本体だけを消します。"
                  + "このアプリは一覧にある別のアプリと ID が同じで、"
                  + "その ID のセーブデータはそちらのものなので、消しません。").localised
        }
        return ("「アプリ本体のみ削除」は設定データなどを残し、アプリ本体のみを削除します。"
              + "「すべて削除」はアプリ本体と設定データなどを含めたすべてを削除します。").localised
    }

    /// What converting an app a second time costs, in the words asked for.
    ///
    /// The time is the one thing worth saying before rather than after: the
    /// largest app staged is sixty-four thousand functions, and a person who
    /// expected a moment would take a stalled phone for a broken one. What
    /// happens to a conversion that does not finish -- the working image is
    /// thrown away first, because the builder will not write over one, and an
    /// app without an image is converted the next time it is started (see
    /// reconvert) -- is no longer said here.
    ///
    /// Naming no app, unlike explainDelete: what this costs is the same
    /// whichever icon asked, and the title above it has already said which.
    private var explainReconvert: String {
        ("もう一度変換を行います。"
       + "アプリによっては時間がかかることがあります。").localised
    }

    /// Everything the host can run, as icons -- and the two buttons in the bar
    /// above them.
    ///
    /// The grid is the one screen. There was a list beside it, chosen with a
    /// button in the corner, and it went: an icon is the thing these apps were
    /// given to be recognised by, and what the list said beyond a name -- the
    /// version, the slice, the file -- the long press says as well.
    private var apps: some View {
        NavigationStack {
            appGrid
            // The grid draws a change of editing -- the badges, the shake --
            // by an animation of its own on the value, and nothing outside it
            // does. See editModeWithoutAnimation.
            .animation(.default, value: editMode)
            // What the tab under it is called, and the same catalog entry: the
            // title said 「ios32」 while this was the only screen there was,
            // and a heading that names the launcher rather than what is under
            // it is one that says nothing on a phone whose tab bar has already
            // said it twice. The 設定 tab has always been titled after itself.
            // Empty while the way out is an item of the band across the top,
            // where the title is beside it. See LauncherTitle.
            .launcherTitle("アプリ")
            .toolbar {
                // Both items are the launcher's own, which the band across
                // the top the way out may be an item of shows none of. See
                // LauncherBarItem.
                LauncherBarItem(controls: GuestChromeWindow.shared.controls, placement: .navigationBarLeading) {
                    // SwiftUI's own. It was a hand-written 編集/完了 pair for
                    // as long as the app had no localisation, because the
                    // app's localisation is exactly where this button takes
                    // its two words from and an app with none is given
                    // English: beside a list written in Japanese it said
                    // "Edit". There is a catalog now, so it says what the
                    // screen around it says.
                    //
                    // Always, where it used to appear only while there was
                    // something to delete. 編集 is the way to the ＋ -- see
                    // below -- so a phone with nothing on it yet is exactly
                    // the phone that needs this button, and hiding it there
                    // would leave no way to put a first app on.
                    //
                    // Nothing is put on it: no style, no disabling, no id, no
                    // transition. What it writes is the binding below.
                    EditButton()
                }
                // The ＋ while the screen is being edited, and nothing the
                // rest of the time. Editing is the mode in which a person is
                // deciding what is on this screen -- adding an app, taking
                // one away -- and 編集 is the one word on it that means
                // "change what is on it". Nothing about adding an app is
                // harder for the extra tap: it is a thing done once per app,
                // from the Files app.
                if editMode.isEditing {
                    LauncherBarItem(controls: GuestChromeWindow.shared.controls, placement: .navigationBarTrailing) {
                        Button { picking = true } label: {
                            Label("追加", systemImage: "plus")
                        }
                        // Nothing may be added on top of a conversion or
                        // another import -- see addBundle for the same sum
                        // from the other side -- and a button that opens a
                        // picker only to refuse what comes back out of it is
                        // worse than one that is plainly out of action.
                        .disabled(model.installing != nil || model.converting != nil)
                    }
                }
            }
            // And the way out, where the system puts a vertical bar beside
            // the launcher or this bar beside the status bar: an item of this
            // toolbar, as the ＋ is, in the bar's column or at the end of the
            // band across the top. See WayOutBarItem. Before the edit mode
            // below, so that the bar's items are still handed the one value.
            .wayOutBarItem(title: model.running?.title)
            // Outside the toolbar and inside the stack, so that the bar's
            // items -- EditButton among them -- and the grid are handed this
            // one value. Around the stack it would be shadowed by the stack's
            // own.
            .environment(\.editMode, editModeWithoutAnimation)
        }
        // Covered by the backdrop above, and taken away as well: a tab bar
        // under black still answers the taps that land on it, and what lands
        // there is a landscape guest's own controls.
        .toolbar(model.running != nil ? .hidden : .visible, for: .tabBar)
        // Inside the tab, unlike the delete confirmation and everything else
        // on the TabView. What those are up there for is that a modifier on a
        // tab's content stops existing while another tab is selected, and each
        // of them has something to answer at a moment nobody chose -- a URL
        // arriving, the app becoming active. This one has nothing to answer:
        // the only thing that raises it is a gesture on this very screen, and
        // while it is up it is modal.
        //
        // An alert, as the delete question is and for its reason: a
        // confirmation dialog with nothing to point at is a narrow panel on
        // iOS 26 and later with no キャンセル in it.
        .alert(reconverting.map { "「%@」を変換し直しますか？".localised($0.title) } ?? "",
               isPresented: Binding(get: { reconverting != nil },
                                    set: { if !$0 { reconverting = nil } })) {
            if let app = reconverting {
                // The default button, drawn with the most weight: converting
                // again is what the question was raised to do.
                Button("再変換") {
                    model.reconvert(app)
                    reconverting = nil
                }
                .keyboardShortcut(.defaultAction)
            }
            Button("キャンセル", role: .cancel) { reconverting = nil }
        } message: {
            Text(explainReconvert)
        }
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: LauncherModel.importable) { result in
            // A picker the person closed themselves arrives here as a failure
            // too, and there is nothing to say about that one. The rest are
            // the picker's own and it has already said them.
            if case .success(let url) = result { model.add(url) }
        }
    }

    /// The edit mode, as EditButton, the grid, the hold, the tap off the
    /// icons and the change of tab write and read it: written with no
    /// animation.
    ///
    /// EditButton sets the edit mode inside withAnimation, and with the
    /// stack's own edit mode that animation reached the bar: 編集 turning into
    /// 完了 and the ＋ arriving were animated changes of the bar's items, and
    /// on iOS 27.0 a press that came while they were running left the button
    /// answering nothing (not on iOS 16, not on 27.2). Measured in Mac
    /// Catalyst's SwiftUI: through this binding the bar is handed the change
    /// with no animation, whatever the writer wrapped it in, and the grid
    /// still animates it, by the animation it has on the value (see apps);
    /// through the stack's own, the bar's update was animated. A transaction
    /// whose animation is nil, and not one that disables animations, so the
    /// grid's own is kept.
    ///
    /// The launcher's state rather than the stack's for that reason alone:
    /// there is still one edit mode, and every reader and writer -- the
    /// button, the bar's ＋, the tiles, the hold, the tap off the icons, the
    /// change of tab -- goes through this.
    private var editModeWithoutAnimation: Binding<EditMode> {
        Binding(get: { editMode },
                set: { mode in
                    withTransaction(Transaction(animation: nil)) { editMode = mode }
                })
    }

    /// Everything the host can run, as icons.
    ///
    /// One scroll rather than pages, which is the one place this deliberately
    /// parts company with the screen it is modelled on. A home screen pages
    /// sideways because it holds everything a phone has ever been given and a
    /// page is how you remember where something is; what is here is a dozen or
    /// two apps somebody chose to convert, and for that a page is a thing to
    /// count through rather than a place. So the whole of it -- the import in
    /// flight and the icons -- is one column under one thumb.
    private var appGrid: some View {
        // Measured rather than assumed. How many icons fit, and how big they
        // are, is a question about the glass, and the same phone turned on its
        // side is a different answer to it -- so the width is read where the
        // grid is actually laid out, inside the safe area and inside the bar,
        // and the style turns it into every number a tile is drawn with. See
        // HomeLook.
        GeometryReader { room in
            let look = HomeLook(style: model.homeStyle, width: room.size.width)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0,
                                                             alignment: .top),
                                         count: look.columns),
                          spacing: look.rowSpacing) {
                    // First, and in the shape of the tile it is about to
                    // become: until the archive has been read there is no app
                    // to draw, and the file is what the person just picked.
                    if let installing = model.installing {
                        Tile(name: installing.file, truncation: .middle) {
                            AppIcon(path: nil, side: look.icon)
                                .overlay {
                                    TileProgress(fraction: installing.fraction, side: look.icon)
                                }
                        }
                    }
                    // By directory rather than by identifier: two bundles
                    // can carry the same CFBundleIdentifier -- that is what
                    // the shadowed state is -- and a grid with two of one id
                    // in it draws the wrong tiles.
                    ForEach(model.apps, id: \.directory) { app in
                        AppTile(app: app,
                                conversion: model.conversion(for: app),
                                launch: { model.launch(app) },
                                delete: { deleting = app },
                                measured: { model.noteIcon(app, at: $0) },
                                actions: { menu(for: app) })
                    }
                }
                .padding(.horizontal, look.margin)
                .padding(.top, look.style == .classic ? 9 * look.scale : 12)
                if model.apps.isEmpty && model.installing == nil {
                    // In the wallpaper's own lettering where there is one:
                    // the page's grey is unreadable on it.
                    Text("アプリがありません")
                        .foregroundStyle(look.style == .classic
                                             ? AnyShapeStyle(Color.white)
                                             : AnyShapeStyle(.secondary))
                        .shadow(color: look.style == .classic ? .black.opacity(0.6) : .clear,
                                radius: 1, y: 1)
                        .padding(.top, 32)
                }
                // ...and the wait taken out of the press.
                //
                // A scroll view holds a touch back before it lets the view
                // under the finger have it, so that a drag which turns out to
                // be a scroll never lights anything up. That delay is why the
                // icon darkened a beat after the finger landed rather than
                // with it, and the home screen does not wait: it dims on
                // contact and gives the dim back the moment the finger starts
                // to travel.
                //
                // There is no SwiftUI spelling for it, and the appearance
                // proxy is the whole process -- a guest's own scroll views
                // included, which are none of the launcher's business. So it
                // is turned off on this one scroll view, found by walking up
                // from here.
                //
                // Inside the scroll view's own content and not behind the
                // scroll view: a background is a sibling, and the thing being
                // looked for has to be an ancestor.
                UnhurriedTouches().frame(width: 0, height: 0)
                // ...and a finger that stays on an icon after its menu has
                // come up, which is the home screen's way into editing. On
                // the same scroll view, found the same way, for the same
                // reason: it is the one view every touch on the grid
                // passes through.
                HoldToEdit(onIcon: { model.hasIcon(at: $0) })
                    .frame(width: 0, height: 0)
                // ...and a tap that lands on no app while the grid is being
                // edited, which is the home screen's other way out of editing:
                // on the same scroll view, found the same way, so a tap on
                // the wallpaper below the last row is one too. The badges
                // hang over the icons' corners, and a tap on one is a delete
                // and not the end of the editing. See HomeTap.
                TapOffTheIcons(offTheIcons: { model.endsEditing(at: $0, reach: look.badgeReach) })
                    .frame(width: 0, height: 0)
            }
            // Behind the scroll view and out under the bars, the way a
            // springboard's wallpaper runs behind its status bar and dock.
            .background { HomeWallpaper(style: look.style) }
            // Down to every tile, so the icon, its press, its ring and its
            // badges are all cut to one corner at one size.
            .environment(\.homeLook, look)
        }
    }

    /// The choices that outlive a session.
    ///
    /// One property per section rather than one long body. Not a matter of
    /// taste: at five sections the Swift type checker gave this up as too big
    /// to solve, and the error it gives for that names no line inside the part
    /// that broke it. A section is also the unit a reader wants -- each is one
    /// setting, its heading and the paragraph that says what it is for.
    private var settings: some View {
        NavigationStack {
            List {
                // 実行方式 is a section only where there is an engine to
                // choose or one waiting for a debugger -- never in a build
                // without the JIT -- and 描画方式 comes directly after it, or
                // first where it is not there. See executionSection.
                executionSection
                rendererSection
                screenSection
                audioBackendSection
                audioSection
                // Only where there is a Taptic Engine to choose: on an iPad
                // or the simulator the two answers feel the same, which is
                // not at all. See Haptics.tapticAvailable.
                if Haptics.tapticAvailable {
                    hapticsSection
                }
                libxml2Section
                paymentsSection
                quarantineSection
                displaySection
                resetSection
                buildSection
            }
            .launcherTitle("設定")
            // The way out, as on the grid's stack. See WayOutBarItem.
            .wayOutBarItem(title: model.running?.title)
        }
        .toolbar(model.running != nil ? .hidden : .visible, for: .tabBar)
    }

    /// The two sections' names, each written once.
    ///
    /// 実行方式 heads its section in both of the shapes it has. 描画方式 is
    /// the heading of its section and the label of its picker too: with one
    /// picker the heading is the only label it shows -- a segmented picker in
    /// a list shows none of its own -- and every other section on this screen
    /// is named after its control. The name pairs with 実行方式, the section
    /// over it where there is one, and goes on from 描画, which the picker
    /// was called while it shared that section. Renaming it is this one word
    /// and its line in Localizable.xcstrings.
    private static let executionTitle: LocalizedStringKey = "実行方式"
    private static let rendererTitle: LocalizedStringKey = "描画方式"

    /// Which engine runs the guest's code.
    ///
    /// The section is there only where it chooses something, or will. A
    /// control that changes nothing is worse than no control, because a
    /// person who suspects the emulator will reach for it first -- which is
    /// why the picker was gone for as long as its other half was a
    /// recompiler no app carried code for. So: the picker where this
    /// process's JIT is ready; the same picker held at インタプリタ and not to
    /// be changed where the app was built with the JIT and is waiting for a
    /// debugger to attach, which is what every launch runs in until one does
    /// and which becomes the picker that can be changed the moment one does,
    /// with nothing relaunched; and no section at all -- not a heading over
    /// nothing -- in a build without the JIT or on a copy that can never run
    /// one. See JitState.row. The renderer is not this section's, so it is
    /// not lost with it: see rendererSection.
    ///
    /// What is under the waiting picker is the build with the JIT's alone
    /// (JitWaitingRows): a button that opens the app that attaches, where it
    /// is installed, and the footer that names it. A build without the JIT
    /// never waits, and has neither the words nor the view.
    ///
    /// A change is used by the next app launched. One that is running keeps
    /// the engine it started with.
    @ViewBuilder
    private var executionSection: some View {
        switch model.jitState.row {
        case .picker:
            Section {
                enginePicker(model.jitState.row)
            } header: {
                Text(Self.executionTitle)
            } footer: {
                let sentence: String =
                    "「JIT」を選択すると、機械語に変換しながらアプリを実行します。"
                    + "動作はインタプリタより高速になり、CPU への負荷は低くなります。"
                Text(sentence.localised)
            }
        case .waiting:
#if IOS32_JIT
            Section {
                enginePicker(model.jitState.row)
                JitWaitingRows(model: model)
            } header: {
                Text(Self.executionTitle)
            } footer: {
                Text(JitWaitingRows.footer)
            }
#else
            EmptyView()
#endif
        case .nothing:
            EmptyView()
        }
    }

    /// JIT / インタプリタ: the person's choice where the row lets it be
    /// chosen, and インタプリタ, greyed, where it does not -- which is the
    /// engine every launch runs in until the JIT is ready (effectiveEngine),
    /// so the picker shows what is true rather than what was chosen.
    ///
    /// Through choose() rather than through $model.engine where it can be
    /// changed, for the reason rendererSection gives.
    private func enginePicker(_ row: JitState.Row) -> some View {
        Picker("エンジン",
               selection: row.choosable
                   ? Binding(get: { model.engine }, set: { model.choose(engine: $0) })
                   : .constant(Engine.interpreter)) {
            ForEach(Engine.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .disabled(!row.choosable)
    }

    /// Which half answers the guest's drawing: Metal, or the system's OpenGL
    /// ES.
    ///
    /// A section of its own, directly under 実行方式 where that section is
    /// shown and first where it is not, and there in every build. It shared
    /// that section once, as its second row, and was its only row where
    /// there was no engine to show -- so the heading changed with the JIT's
    /// state. Now each of the two is one setting with its own heading and
    /// its own paragraph, as every other section on this screen is, and the
    /// engine's coming and going moves nothing here.
    private var rendererSection: some View {
        Section {
            // Through choose() rather than through $model.renderer, because
            // this is the one place a person picks it and so the one write
            // that should be remembered. See choose() for the write that must
            // not be.
            Picker(Self.rendererTitle,
                   selection: Binding(get: { model.renderer },
                                      set: { model.choose(renderer: $0) })) {
                ForEach(Renderer.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text(Self.rendererTitle)
        } footer: {
            let sentence: String =
                "「Metal」を選択すると OpenGL ES を Metal に変換して呼び出します。"
                + "描画に問題があるときは「OpenGL ES」を試してください。"
            Text(sentence.localised)
        }
    }

    /// Where the guest's picture lands on a display it was never drawn for.
    private var screenSection: some View {
        Section {
            Picker("画面サイズ",
                   selection: Binding(get: { model.screen },
                                      set: { model.choose(screen: $0) })) {
                ForEach(ScreenFit.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            // One switch or the other, never both. It is the same mechanism
            // under each -- the app is told the size the display actually has
            // -- but not the same thing to the person reading it: on a phone
            // it is a taller screen than the app was drawn for, and on a
            // tablet it is the difference between an iPhone app scaled up to
            // fill the glass and one laid out at the tablet's own size.
            //
            // Only alongside 自動, either way. A 3:2 frame is a shape rather
            // than a size, and a size has nothing to say about a shape -- so
            // the switch is shown regardless and answerable only where it
            // means something.
            //
            // The tablet's switch on an open iPhone Duo as well, under its own
            // name: the decision is the iPad's, and the device is not one. See
            // LauncherModel.onTabletScreen.
            if model.onTabletScreen {
                let optimised = Binding(get: { model.padOptimised },
                                        set: { model.choose(padOptimised: $0) })
                Group {
                    if model.isPad {
                        Toggle("iPhoneアプリをiPadに最適化", isOn: optimised)
                    } else {
                        Toggle("iPhoneアプリを開いた画面に最適化", isOn: optimised)
                    }
                }
                .disabled(model.screen != .automatic)
            } else {
                Toggle("画面を広く使う",
                       isOn: Binding(get: { model.expanded },
                                     set: { model.choose(expanded: $0) }))
                    .disabled(model.screen != .automatic)
            }
        } header: {
            Text("画面サイズ")
        } footer: {
            // Says what each answer does, and then what the switch beside
            // them does -- including that it can break an app, because it
            // tells an app of 2011 a screen no device of its day had.
            // Assembled into a `let` first: written inline, the concatenation
            // and the modifier together are more than the type checker will
            // take in one expression.
            let common: String =
                "「自動」は表示可能な範囲でアプリを表示します。"
                + "「3:2」は iPhone 4S までの表示範囲を再現します。"
            let phone: String =
                "「画面を広く使う」は、この端末の画面サイズをアプリに伝えます。"
                + "最大サイズで表示しますが、"
                + "アプリによっては表示が壊れることがあります。"
            let pad: String =
                "「iPhoneアプリをiPadに最適化」は、iPhone の画面ではなく"
                + "この iPad の大きさをアプリに伝えます。入れないときは"
                + "iPhone の画面のまま拡大して表示します。"
            let open: String =
                "「iPhoneアプリを開いた画面に最適化」は、iPhone の画面ではなく"
                + "開いた画面の大きさをアプリに伝えます。入れないときは"
                + "iPhone の画面のまま拡大して表示します。"
            let mine = model.onTabletScreen ? (model.isPad ? pad : open) : phone
            Text(common.localised + mine.localised)
        }
    }

    /// Everything back to what it ships as.
    ///
    /// At the bottom, because it is the way out rather than a setting: two of
    /// the sections above are diagnostics, and somebody who has been switching
    /// them to find where a symptom comes from wants one move back to the
    /// shipped configuration rather than to remember which of five they moved.
    /// Disabled while nothing has moved, which is also how it says so.
    private var resetSection: some View {
        Section {
            Button("規定値に戻す".localised) { model.resetSettings() }
                .disabled(model.settingsAreDefault)
        } footer: {
            Text("すべての設定を初期状態に戻します。".localised)
        }
    }

    /// When the copy on this device was built.
    ///
    /// A fix that is on the Mac and a fix that is on the phone are two
    /// different things, and from the phone there has been no way to tell them
    /// apart: the icon and the name are the same either way, so "the build
    /// installed on the device" has meant whatever was last installed, which
    /// is not always what the person testing believes. One line answers it
    /// without a cable.
    ///
    /// Read from the executable's own modification date rather than from a
    /// version string, because a version string is only as fresh as the last
    /// time somebody remembered to change it, and this is exactly the question
    /// nobody wants to have to remember.
    private var buildSection: some View {
        Section {
            // The licences and the privacy policy first, then the build and its
            // logs: the four rows that are about the app rather than a setting
            // of it, in one group.
            licensesRow
            privacyPolicyRow
            LabeledContent("ビルド".localised, value: Self.builtAt)
                .textSelection(.enabled)
            // ...and the logs, off the device without a cable.
            //
            // The log of a failing run is the whole of the evidence, and it
            // has been reachable only through devicectl -- so a phone that
            // cannot be plugged in at the moment is a phone whose failure
            // cannot be looked at at all. Every kept run goes, not just the
            // live one: the interesting run is usually not the one running
            // now. See Ios32Runtime.logPaths.
            if !Self.logURLs.isEmpty {
                LogShareButton(urls: { Self.logURLs })
            }
        }
    }

    /// The licences of what the app is made of, as an App Store app lists them: one row, which
    /// opens the list (LicensesView), each entry of which opens its text.
    ///
    /// The first row of the build's section, above the build and the log button: like them it is
    /// about the app rather than a setting of it, so the three are one group at the end of the
    /// screen, and the group has no heading or footer because each row's name says what it is.
    private var licensesRow: some View {
        NavigationLink {
            LicensesView()
        } label: {
            Text("ライセンス")
        }
    }

    /// Where the privacy policy is read: PRIVACY.md in the repository, as GitHub
    /// shows it. It is the address App Store Connect is given as well.
    static let privacyPolicyAddress = "https://github.com/i4M1k0SU/purple-emulator/blob/main/PRIVACY.md"

    /// The privacy policy, which App Review asks to be reachable from inside the
    /// app: a row after the licences that opens it in the browser.
    @ViewBuilder private var privacyPolicyRow: some View {
        if let address = URL(string: Self.privacyPolicyAddress) {
            Link("プライバシーポリシー", destination: address)
        }
    }

    /// The log files, as URLs, newest first.
    ///
    /// Read each time the section is built rather than once, because a run
    /// that has just ended is exactly the one somebody is about to send.
    private static var logURLs: [URL] {
        Ios32Runtime.logPaths().map { URL(fileURLWithPath: $0) }
    }

    /// The executable's modification date and the commit it was built from,
    /// as one line: "2026-09-01 12:34 (deadbee+)".
    ///
    /// One row and not two, because the two halves answer the same question --
    /// which build is this -- and somebody reading it off a phone to somebody
    /// else reads it as one string. A `+` on the end of the hash means the
    /// tree had edits in it that the commit does not name.
    ///
    /// The date is the executable's own rather than a version string, because
    /// a version string is only as fresh as the last time somebody remembered
    /// to change it, and this is exactly the question nobody wants to have to
    /// remember.
    private static let builtAt: String = {
        var stamp = "?"
        if let url = Bundle.main.executableURL,
           let at = (try? FileManager.default
               .attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            stamp = f.string(from: at)
        }
        // Out of a file in the bundle, not out of Info.plist.
        //
        // It used to be a plist key, and it stopped arriving the day the
        // target started generating its Info.plist: ProcessInfoPlistFile now
        // runs *after* the last script phase and writes the merged plist over
        // whatever the stamp put there. The script said "stamped 0a89941" on
        // every build and the key was not in the product -- a diagnostic that
        // reports success and delivers nothing, which is the shape this
        // project keeps paying for.
        //
        // A plain file in the bundle is written by the same phase, is sealed
        // by the code signature that follows it, and nothing merges it with
        // anything. The plist key is still read as a fallback so that a build
        // already on a device goes on answering.
        var commit = ""
        if let url = Bundle.main.url(forResource: "ios32-commit",
                                     withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            commit = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if commit.isEmpty {
            commit = Bundle.main
                .object(forInfoDictionaryKey: "Ios32Commit") as? String ?? ""
        }
        guard !commit.isEmpty else { return stamp }
        // Seven, which is what git prints when it is asked for a short hash
        // and what a person can read back over the phone without losing their
        // place. Trimmed here as well as at the stamp, because a build already
        // on a device carries whatever length it was stamped with.
        let dirty = commit.hasSuffix("+")
        if dirty { commit.removeLast() }
        commit = String(commit.prefix(7)) + (dirty ? "+" : "")
        // A build with the JIT in it says so at the end: one commit is two
        // builds, the App Store's without the JIT and the one beside it with,
        // and which of the two is on a phone is the next question after which
        // commit. Said here rather than stamped, because the stamp is the
        // commit and make_ipa.sh compares it with the tree's.
#if IOS32_JIT
        commit += "-JIT"
#endif
        return "\(stamp) (\(commit))"
    }()

    /// Which implementation answers the guest's OpenAL calls.
    ///
    /// AVAudioEngine first and OpenAL second, the order AudioBackend's cases
    /// are in, with OpenAL the default all the same. See AudioBackend.
    private var audioBackendSection: some View {
        Section {
            Picker("音声の実装",
                   selection: Binding(get: { model.audioBackend },
                                      set: { model.choose(audioBackend: $0) })) {
                // By the case and not by its Identifiable id, which is the
                // saved number: OpenAL's 0 is the first segment's position
                // and AVAudioEngine's 1 the second's, the other way round
                // from where they are drawn, so a picker that took an id for
                // a position would show the one not chosen. The tag is the
                // case and so is the id, and there is no number to confuse.
                ForEach(AudioBackend.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            // Named for what it does, as 音声バッファ below is: the footers
            // say which sound each of the two is about -- the effects here,
            // the music and the films there -- so that the pair do not read
            // as one setting split in half.
            Text("音声の実装")
        } footer: {
            // Says what it chooses, what the first answer does, and which is
            // the one to go back to: OpenAL is the default and works, and
            // whether the replacement is as good is the question this switch
            // exists to let somebody answer.
            let sentence: String =
                "効果音を鳴らす仕組みを選択します。"
                + "「AVAudioEngine」を選択すると OpenAL を AVAudioEngine に変換して呼び出します。"
                + "音声に問題があるときは「OpenAL」を試してください。"
            Text(sentence.localised)
        }
    }

    /// What a guest's request to vibrate becomes.
    private var hapticsSection: some View {
        Section {
            Picker("振動",
                   selection: Binding(get: { model.haptics },
                                      set: { model.choose(haptics: $0) })) {
                ForEach(Haptics.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("振動")
        } footer: {
            let sentence: String =
                "当時のアプリはフィードバック目的で、バイブレーターを一瞬振動させることがあります。"
                + "「バイブレーション」を選択すると、当時の挙動を尊重します。"
                + "「Taptic」を選択すると、バイブレーターの代わりに "
                + "Taptic を用いてフィードバックを行います。"
            Text(sentence.localised)
        }
    }

    /// Which libxml2 answers an app that links it. See Libxml2Choice.
    private var libxml2Section: some View {
        Section {
            Picker("libxml2",
                   selection: Binding(get: { model.libxml2 },
                                      set: { model.choose(libxml2: $0) })) {
                ForEach(Libxml2Choice.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            // A library's name, written the same in both languages, so it has
            // no entry in the catalog -- for the reason OpenAL does not.
            Text(verbatim: "libxml2")
        } footer: {
            // Says what the fallback is, because otherwise ホスト版 reads as a
            // switch that is sometimes ignored: an app it cannot answer whole
            // gets バンドル版 whatever this says, and the log says why.
            let sentence: String =
                "アプリが XML を読み込む際に使用されるライブラリ。"
                + "「バンドル版」を選択すると、バンドルしている旧バージョンの libxml2 が使用されます。"
                + "「ホスト版」を選択すると、この端末の libxml2 が使用されます。"
                + "ホスト版で対応できない関数が使用されているアプリでは、"
                + "この設定にかかわらず、バンドル版が使用されます。"
            Text(sentence.localised)
        }
    }

    /// What a guest's StoreKit says when it asks whether purchases are
    /// allowed. See paymentsAllowed on the model.
    private var paymentsSection: some View {
        Section {
            Toggle("課金できる端末として答える",
                   isOn: Binding(get: { model.paymentsAllowed },
                                 set: { model.choose(paymentsAllowed: $0) }))
        } header: {
            Text("アプリ内課金")
        } footer: {
            // Says last that nothing can be bought either way, so that the
            // switch is not read as one that turns purchases on.
            let sentence: String =
                "「オフ」にすると、アプリ内課金が無効として振る舞います。"
                + "オフで動かないアプリがあるときのみ、「オン」に切り替えてください。"
                + "どちらの設定であっても既に購入はできません。"
            Text(sentence.localised)
        }
    }

    /// How much sound is kept ahead of the speaker, which is how late it is.
    private var audioSection: some View {
        Section {
            // The number above the slider, because a slider without one is a
            // feeling rather than a setting -- and this is the only control
            // here whose value a person will want to write down and come back
            // to. Monospaced digits so it does not jitter as it is dragged.
            HStack {
                Text("音声バッファ".localised)
                Spacer()
                Text("\(model.audio) ms").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(model.audio) },
                                  set: { model.choose(audio: Int($0)) }),
                   in: Double(AudioDepth.minimum)...Double(AudioDepth.maximum),
                   step: Double(AudioDepth.step))
        } header: {
            Text("音声バッファ")
        } footer: {
            // The one setting here whose obvious reading is the wrong one: a
            // bigger buffer looks like a better buffer, and it is not. So the
            // footer says what each way costs as well as what it buys. See
            // AudioDepth for where the numbers came from.
            //
            // The `: String` is load-bearing, not decoration: a chain of
            // literals handed straight to a modifier is enough to make the
            // Swift type checker give up on the whole section. Naming the type
            // is what stops it exploring.
            let sentence: String =
                "BGM や映像の音声のバッファを設定します。"
                + "大きく設定すると音が途切れにくくなりますが、遅延が大きくなります。"
                + "小さく設定すると遅延は減りますが、音が途切れることがあります。"
            Text(sentence.localised)
        }
    }

    /// The readout over a running guest, which is about the screen rather than
    /// about the guest.
    ///
    /// Its three numbers are the answer to "why is it slow": the frame rate
    /// says whether it is, and the other two whether it is the processor that
    /// is full, or the GPU, or neither.
    private var displaySection: some View {
        Section {
            Toggle("システム情報を表示",
                   isOn: Binding(get: { model.showSystemInfo },
                                 set: { model.choose(showSystemInfo: $0) }))
        } header: {
            Text("画面")
        } footer: {
            // What it shows, then the two things about the numbers that
            // would otherwise read as the instrument being broken: a CPU
            // usage past 100 after a percent sign, and a GPU line that is
            // there under one renderer and not the other. That the CPU's is
            // time and not work -- the same work reads higher on the
            // efficiency cores or at a low clock -- is docs/debugging.md's
            // to say ("Time is not work"), and the log's `ios32: cpu:` line
            // is what says the work.
            let counter: String =
                "「オン」にすると FPS・CPU 使用率・GPU 使用率を画面上に表示します。"
                + "CPU 使用率は 1 コアを 100% とするため、"
                + "複数のコアが使用されると 100% を超えて表示されます。"
                + "GPU 使用率は、描画方式が Metal の時のみ表示されます。"
            Text(counter.localised)
        }
    }

    /// How long freed guest memory is kept out of circulation.
    private var quarantineSection: some View {
        Section {
            Picker("メモリの遅延再利用",
                   selection: Binding(get: { model.quarantine },
                                      set: { model.choose(quarantine: $0) })) {
                // By the case, for the reason audioBackendSection gives:
                // these saved numbers, 1 and 2, are not the positions either.
                ForEach(Quarantine.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("メモリの遅延再利用")
        } footer: {
            let sentence: String =
                "解放されたメモリをすぐに使い回さず確保しておくサイズです。"
                + "当時のアプリには、解放したはずの場所に書き込む挙動をするものがあります。"
                + "多いほど安全ですが、その分メモリを消費します。"
            Text(sentence.localised)
        }
    }

    /// What a long press offers: the three facts about an app that cannot be
    /// seen from the outside, its two verbs, and the one place a mod
    /// directory is made.
    ///
    /// 削除 is always here -- every app is one a person added and so one they
    /// may take away -- and 再変換 only while there is an image to rebuild, so
    /// an app waiting to be converted gets one line fewer.
    ///
    /// The facts are here because the grid has nowhere else to put them: a
    /// tile is an icon and one line of name, and the version is the one thing
    /// that tells two copies of the same game apart while the slice says which
    /// half of a fat binary is actually running.
    ///
    /// The file name is first because it is the one of the three that is not
    /// about the app but about the copy of it on this phone: it is what the
    /// Files app shows, and a person who is here to tell two bundles apart --
    /// which is most of why this menu exists -- is looking for it rather than
    /// reading down to it. Unlocalised and unlabelled, because a file name is
    /// neither a sentence nor something a translation may touch.
    ///
    /// Plain Text rather than disabled buttons. A greyed line in a menu reads
    /// as something that would work under other circumstances, and these are
    /// not controls that have been turned off; they are the answer.
    @ViewBuilder
    private func menu(for app: Ios32AppEntry) -> some View {
        Text(app.bundleFileName)
        Text(versionLine(for: app))
        Text(archLine(for: app))
        if model.canReconvert(app) {
            Button { reconverting = app } label: {
                Label("再変換", systemImage: "arrow.clockwise")
            }
        }
        // Greyed rather than hidden once the directory is there, so the menu
        // keeps one shape and still says where a mod goes.
        if !app.identifier.isEmpty {
            Button { model.makeModDirectory(for: app) } label: {
                Label("modディレクトリを作成", systemImage: "folder.badge.plus")
            }
            .disabled(model.hasModDirectory(app))
        }
        Button(role: .destructive) { deleting = app } label: {
            Label("削除", systemImage: "trash")
        }
    }

    /// What the app calls itself, or the fact that it does not.
    ///
    /// An app of this era filled CFBundleShortVersionString in far more often
    /// than not, and the ones that did not are usually the ones that never
    /// went through the store -- so the absence is worth a sentence rather
    /// than a dash, which would read as the launcher having failed to look.
    private func versionLine(for app: Ios32AppEntry) -> String {
        guard let version = app.version, !version.isEmpty else {
            return "バージョンの記載がありません".localised
        }
        return "バージョン %@".localised(version)
    }

    /// Which slice of the app's binary the conversion took.
    ///
    /// Missing means one thing here and not several: the slice is read out of
    /// the image's own header, so an app that has not been converted has no
    /// answer rather than an unknown one. The line says so, because "-" in
    /// that position invites somebody to go looking for a broken bundle.
    private func archLine(for app: Ios32AppEntry) -> String {
        guard let arch = app.architectureName, !arch.isEmpty else {
            return "アーキテクチャは変換すると分かります".localised
        }
        return "アーキテクチャ %@".localised(arch)
    }
}

/// The launcher's two tabs, as the TabView's selection. See LauncherView.tab.
private enum LauncherTab: Hashable {
    case apps, settings
}

/// The shape every cell of the grid has: a picture, and one line of name
/// under it.
///
/// One line, and never two. A grid whose cells are different heights is not a
/// grid, and the wrapping is what makes them different: one staged app's name
/// is four characters and another's is thirty-one, so at two lines allowed the
/// second row of icons would sit lower under the long names than under the
/// short ones. What a name that will not fit gets instead is its ending taken
/// off and an ellipsis put there, which is what a home screen has always done
/// -- and the long press, which says the whole of it in a menu.
private struct Tile<Icon: View>: View {
    let name: String
    /// Which end of a name that will not fit is dropped. The default is the
    /// end, because a title is read from its beginning; a file name is the
    /// exception and says so where it is built.
    var truncation: Text.TruncationMode = .tail
    @ViewBuilder let icon: () -> Icon
    /// The style's gap and lettering. See HomeLabel.
    @Environment(\.homeLook) private var look

    var body: some View {
        VStack(spacing: look.labelGap) {
            icon()
            Text(name)
                .modifier(HomeLabel(look: look))
                .lineLimit(1)
                .truncationMode(truncation)
                // Said, rather than left to whatever the cell inherits: a
                // long name is truncated against the width of the cell, and a
                // Text that has not been given one is offered the whole grid.
                .frame(maxWidth: .infinity)
        }
    }
}

/// How far something has got, drawn over the icon it is happening to.
///
/// The ring is the App Store's idiom for exactly this and it is the right one
/// here: what is underneath is the app being worked on, so the progress
/// belongs on top of it rather than in a bar somewhere else on the screen. The
/// list, which has room for a line under the title, keeps its bar.
private struct TileProgress: View {
    let fraction: Double
    let side: CGFloat
    /// The corner to cut the sheet to, which is the icon's.
    @Environment(\.homeLook) private var look

    var body: some View {
        ZStack {
            look.shape(side)
                .fill(Color.black.opacity(0.5))
            // Never quite nothing. A conversion that has just started is at
            // zero for a second or two, and a ring with no arc drawn on it is
            // indistinguishable from a dimmed icon that is not doing anything.
            Circle()
                .trim(from: 0, to: max(fraction, 0.02))
                .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(12)
        }
    }
}

/// Where one icon has been drawn, on its way up out of the grid.
///
/// What it is for is the animation that grows an app out of the icon it was
/// started from -- see LauncherModel.noteIcon and GuestTransition.
///
/// The empty rectangle is skipped rather than taken, and that is the whole of
/// why this is not the two-line reduction everybody writes. Each AppTile reads
/// its own answer back immediately above the background that wrote it, so there
/// is only ever one real value -- but the tile's *own* subtree sets nothing and
/// contributes the default, and with a plain `value = nextValue()` the default
/// arrived last and won. Every icon reported {0, 0, 0, 0}, every launch found
/// no rectangle to grow from, and the grid quietly went on sliding in from the
/// side with nothing anywhere saying why.
private struct IconFrame: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        guard next != .zero else { return }
        value = next
    }
}

/// The dim an icon takes while a finger is on it.
///
/// A home screen answers the touch before it answers the tap, and this screen
/// did not: an icon pressed on the grid stayed exactly as it was until a whole
/// guest arrived over it, or until a conversion started drawing on it, and for
/// that second or so a press that landed and a press that missed looked alike.
///
/// A style on the Button rather than a gesture beside it, because the Button
/// has already worked the whole thing out. `isPressed` is its own press, and
/// it is all three of the things wanted here: it is true the moment the finger
/// lands rather than after some minimum duration, it goes false again when the
/// finger leaves the icon or the touch is cancelled -- which is what a scroll
/// begun on an icon does -- and it is set by the same recogniser that decides
/// the tap, so the dim and the launch cannot disagree about whether a press
/// happened. A DragGesture(minimumDistance: 0) alongside would have none of
/// that: it goes on tracking after the finger has left the icon, and inside a
/// ScrollView it argues with the scroll for the same touch.
///
/// Over the icon and nothing else. The name is drawn by the Tile, outside the
/// Button, so it is not this style's to dim -- which is what SpringBoard does
/// as well, and one more thing that falls out of the target being the icon.
private struct IconPress: ButtonStyle {
    /// The icon's own side, because the dim is cut to the icon's own corners:
    /// what the label measures is the square, and what is drawn inside it is
    /// rounded off well short of the corners of that square.
    let side: CGFloat
    /// Whether a tap here does anything at all. The rule the shadowed copy is
    /// drawn by -- something which cannot be tapped should not look like it
    /// can -- is a rule about the press as well, and an icon under 編集 is not
    /// answering taps.
    let responds: Bool
    /// The style's corner, which is the icon's.
    let look: HomeLook

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // Clear rather than absent when there is no finger down, so that
            // what the press changes is one number on one shape.
            .overlay {
                look.shape(side)
                    .fill(Color.black.opacity(
                        configuration.isPressed && responds ? 0.3 : 0))
            }
    }
}

/// "ログを送る", with the share sheet put up from UIKit rather than by ShareLink.
///
/// ShareLink did nothing at all on iOS 16 -- reported from an iPad on 16.5.1,
/// which is the one person who most needed to send a log, since nothing else
/// on that iPad worked either. Not seen here: the 16.4 simulator takes no
/// injected touch, so what ShareLink tripped on is not known. What is known is
/// that it finds by itself both the controller to present from and the place
/// to anchor the popover an iPad needs, and those are the two things this
/// names instead: the popover points at the row's own view, and the sheet
/// goes up from whatever that view's window already has on top.
/// UIActivityViewController has been presented this way since long before 16,
/// and on a phone the anchor is simply not used.
///
/// The URLs are asked for at the tap, not when the row is built, because a
/// run that has just ended is exactly the one somebody is about to send.
private struct LogShareButton: View {
    let urls: () -> [URL]
    @State private var anchor = ShareAnchor.Box()

    var body: some View {
        Button {
            present()
        } label: {
            Label("ログを送る".localised, systemImage: "square.and.arrow.up")
        }
        .background(ShareAnchor(box: anchor))
    }

    private func present() {
        guard let view = anchor.view, let window = view.window,
              var top = window.rootViewController else { return }
        while let shown = top.presentedViewController, !shown.isBeingDismissed {
            top = shown
        }
        let sheet = UIActivityViewController(activityItems: urls(),
                                             applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = view.bounds
        }
        top.present(sheet, animated: true)
    }
}

/// A view of no consequence behind the share row, kept so that the sheet has
/// something real to point at and a window to be presented in.
private struct ShareAnchor: UIViewRepresentable {
    final class Box {
        weak var view: UIView?
    }

    let box: Box

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        box.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        box.view = view
    }
}

/// The scroll view this is placed in, told to stop holding touches back.
///
/// UIScrollView delays handing a touch to the view under it by about a sixth
/// of a second, so that a drag which becomes a scroll never lights up whatever
/// it started on. For a grid of icons that is the wrong trade: the home screen
/// dims on contact and takes the dim back when the finger travels, and a
/// sixth of a second late reads as the tap not having registered.
///
/// Reached by walking up from a view of no size rather than through
/// UIScrollView.appearance(), which would be every scroll view in the process
/// -- the guest's own included, where a delay that a 2010 app was written
/// against is not the launcher's to remove.
private struct UnhurriedTouches: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    // On the turn after this one, and not here. At the moment SwiftUI updates
    // a representable the view it made is not yet where it will end up: the
    // walk from it reaches two or three views and stops, and the scroll view
    // is above none of them. Asked again once the layout has settled, it is
    // one level up. Written the wrong way round first and the log said so,
    // which is what the line at the end of the walk is for.
    func updateUIView(_ view: UIView, context: Context) {
        DispatchQueue.main.async { relax(from: view) }
    }

    private func relax(from view: UIView) {
        var up = view.superview
        while let one = up {
            if let scroll = one as? UIScrollView {
                scroll.delaysContentTouches = false
                return
            }
            up = one.superview
        }
        // Nothing above this is a scroll view, which means the press is back
        // to arriving a beat late and nothing else would say so. The shape of
        // this view is SwiftUI's and not contractual, so the day it changes,
        // this is the line that says which day.
        if !Self.complained {
            Self.complained = true
            print("ios32: nothing above the grid is a scroll view; a press "
                  + "will arrive a beat late")
        }
    }

    nonisolated(unsafe) private static var complained = false
}

/// A finger that stays on an icon after its menu has come up, which is the
/// home screen's way into editing: the menu goes, and the grid is edited as
/// 編集 would have it.
///
/// The menu is SwiftUI's .contextMenu, which is UIContextMenuInteraction: on
/// a phone with 3D Touch a firm press brings it up, and on one without, a
/// long press does -- the system's choice and not this file's. What this
/// adds is the time after it. The finger is watched from where it landed by
/// a recogniser on the grid's scroll view, found by walking up as
/// UnhurriedTouches finds it, and at HomeHold.duration from the touch, if it
/// has neither lifted nor drifted, the edit mode is set to active -- the
/// value 編集 sets, through the same binding -- and every menu in the window
/// is told to go.
private struct HoldToEdit: UIViewRepresentable {
    /// Whether a point in the window is on an app's icon. See
    /// LauncherModel.hasIcon.
    let onIcon: (CGPoint) -> Bool
    /// The edit mode EditButton writes, from inside the stack. A hold sets it
    /// to active and nothing else: there is no second state for editing.
    @Environment(\.editMode) private var editMode

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    func makeCoordinator() -> HomeHoldRecogniser { HomeHoldRecogniser() }

    // The closures each update, since the view they were made in is a value
    // that SwiftUI makes again; and the walk on the turn after, for the reason
    // UnhurriedTouches walks then.
    func updateUIView(_ view: UIView, context: Context) {
        let watch = context.coordinator
        let mode = editMode
        watch.editing = mode?.wrappedValue.isEditing == true
        watch.onIcon = onIcon
        watch.held = { mode?.wrappedValue = .active }
        DispatchQueue.main.async { watch.install(from: view) }
    }
}

/// The watch HoldToEdit puts on the grid's scroll view.
///
/// It takes nothing from anyone. It recognises alongside every other
/// recogniser, can be prevented by none and prevents none, delays no touch
/// and cancels none, so the scroll, the icon's press and the menu's own long
/// press go on exactly as they were; all it does is note where a finger on an
/// icon landed and whether it is still there. HomeHold decides.
///
/// And it does not lean on being told of the touch after the menu is up.
/// Whether UIKit goes on delivering a finger to a recogniser on the view
/// under it once a menu has taken that finger is not something its documents
/// say, so at the moment it is due the touch itself is asked -- its phase and
/// where it is now -- whatever this was or was not told on the way.
private final class HomeHoldRecogniser: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var editing = false
    var onIcon: (CGPoint) -> Bool = { _ in false }
    var held: () -> Void = {}

    private var touch: UITouch?
    private var hold: HomeHold?
    private var timer: Timer?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    /// Onto the scroll view above `view`, once.
    func install(from view: UIView) {
        guard self.view == nil else { return }
        var up = view.superview
        while let one = up {
            if let scroll = one as? UIScrollView {
                scroll.addGestureRecognizer(self)
                return
            }
            up = one.superview
        }
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive t: UITouch) -> Bool {
        !editing && touch == nil && onIcon(t.location(in: nil))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard touch == nil, let t = touches.first else { return }
        touch = t
        hold = HomeHold(from: t.location(in: nil), began: t.timestamp)
        // In the common modes: the menu's presentation and a scroll both run
        // the run loop in another mode, and the moment this is due is very
        // likely inside one of them. A hundredth late rather than early, so
        // that the hold is due when it is asked.
        let wait = max(HomeHold.duration - (ProcessInfo.processInfo.systemUptime - t.timestamp), 0) + 0.01
        let due = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.due() }
        }
        RunLoop.main.add(due, forMode: .common)
        timer = due
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touch, touches.contains(t) else { return }
        hold?.moved(to: t.location(in: nil))
        if hold?.holding == false { letGo() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touch, touches.contains(t) else { return }
        letGo()
    }

    // Not the end of the watch: a cancel here may be the menu taking the
    // finger and not the finger leaving. `due` asks the touch.
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touch, touches.contains(t) else { return }
        state = .failed
    }

    /// HomeHold.duration from the touch: the touch is asked where it is and
    /// whether it is still down, and HomeHold whether that is a hold.
    private func due() {
        timer = nil
        guard let t = touch, var hold else { return }
        switch t.phase {
        case .began, .moved, .stationary:
            hold.moved(to: t.location(in: nil))
        default:
            hold.lifted()
        }
        let done = hold.done(at: ProcessInfo.processInfo.systemUptime) && !editing
        let window = view?.window
        letGo()
        guard done else { return }
        held()
        if let window { Self.closeMenus(in: window) }
    }

    /// Every context menu in the window, told to go: whichever view SwiftUI
    /// gave the interaction to, and a no-op on one that is not showing.
    private static func closeMenus(in view: UIView) {
        for case let menu as UIContextMenuInteraction in view.interactions {
            menu.dismissMenu()
        }
        for sub in view.subviews { closeMenus(in: sub) }
    }

    private func letGo() {
        timer?.invalidate()
        timer = nil
        touch = nil
        hold = nil
        if state == .possible { state = .failed }
    }
}

/// A tap on the grid that lands on no app while the grid is being edited,
/// which ends the editing as 完了 does: the home screen's other way out of it.
///
/// Watched by a recogniser on the grid's scroll view, found by walking up as
/// UnhurriedTouches finds it, so a tap anywhere the grid is -- between the
/// icons, on a name, on the wallpaper below the last row -- reaches it. What
/// it does not see is a touch on an icon or on a badge over an icon's corner
/// (HomeTap): a tap on an icon while the grid is edited still does what it
/// did, which is nothing (AppTile.tapped), and one on a badge still deletes.
/// A tap that ends the editing sets the edit mode to inactive -- the value
/// 完了 sets, through the same binding, so the bar is handed it with no
/// animation and the grid animates it by its own.
private struct TapOffTheIcons: UIViewRepresentable {
    /// Whether a point in the window is off every app's icon and its badges.
    /// See LauncherModel.endsEditing.
    let offTheIcons: (CGPoint) -> Bool
    /// The edit mode EditButton writes, from inside the stack. A tap sets it
    /// to inactive and nothing else: there is no second state for editing.
    @Environment(\.editMode) private var editMode

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    func makeCoordinator() -> HomeTapRecogniser { HomeTapRecogniser() }

    // The closures each update, since the view they were made in is a value
    // that SwiftUI makes again; and the walk on the turn after, for the reason
    // UnhurriedTouches walks then.
    func updateUIView(_ view: UIView, context: Context) {
        let watch = context.coordinator
        let mode = editMode
        watch.editing = mode?.wrappedValue.isEditing == true
        watch.offTheIcons = offTheIcons
        watch.tapped = { mode?.wrappedValue = .inactive }
        DispatchQueue.main.async { watch.install(from: view) }
    }
}

/// The watch TapOffTheIcons puts on the grid's scroll view.
///
/// UIKit's own tap, so what a tap is -- one finger, down and up without
/// travelling -- is the system's answer and a drag that scrolls the grid is
/// none. It takes nothing from anyone, as HomeHoldRecogniser does: it
/// recognises alongside every other recogniser, can be prevented by none and
/// prevents none, and delays and cancels no touch. And it is given no touch at
/// all unless the grid is being edited and the touch lands off the icons, so
/// the rest of the time the grid is touched exactly as if it were not there.
private final class HomeTapRecogniser: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    var editing = false
    var offTheIcons: (CGPoint) -> Bool = { _ in false }
    var tapped: () -> Void = {}

    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(recognised))
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    /// Onto the scroll view above `view`, once.
    func install(from view: UIView) {
        guard self.view == nil else { return }
        var up = view.superview
        while let one = up {
            if let scroll = one as? UIScrollView {
                scroll.addGestureRecognizer(self)
                return
            }
            up = one.superview
        }
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive t: UITouch) -> Bool {
        takes(t.location(in: nil))
    }

    /// Whether a touch that lands at `point`, in the window, is one this
    /// watches: while the grid is being edited, and off every icon.
    func takes(_ point: CGPoint) -> Bool {
        editing && offTheIcons(point)
    }

    /// A tap, which UIKit says only of a touch this was given.
    @objc func recognised() {
        guard editing else { return }
        tapped()
    }
}

/// One app on the grid.
///
/// The icon is the whole of the touch target, which is the rule the home
/// screen has always kept and the reason the name is outside the button rather
/// than disabled inside it: a two-character title and a thirty-character one
/// would otherwise be two different sizes of thing to aim at, and the wide one
/// would reach into the gap beside its neighbour. It is also why the long
/// press is on the icon -- one target, two gestures, and nothing under the
/// words at all.
private struct AppTile<Actions: View>: View {
    let app: Ios32AppEntry
    /// How far this app's own conversion has got, when it is the one running.
    var conversion: Conversion? = nil
    /// Starts the app -- converting it first, for one that has not been. See
    /// LauncherModel.prepare.
    let launch: () -> Void
    let delete: () -> Void
    /// Where this icon has come out on the glass, told upwards every time the
    /// grid lays it out. See LauncherModel.noteIcon for what it is for.
    let measured: (CGRect) -> Void
    @ViewBuilder let actions: () -> Actions
    /// From inside the stack, where it is LauncherView's edit mode -- the one
    /// EditButton writes. Read and never written here: the shake follows it.
    @Environment(\.editMode) private var editMode
    /// The style the grid is drawn in, and its numbers. See HomeLook.
    @Environment(\.homeLook) private var look
    /// Which way the icon is leaning while it shakes. See jiggle.
    @State private var leaning = false

    private var editing: Bool { editMode?.wrappedValue.isEditing == true }

    /// Whether a tap on this icon does anything, which is what decides whether
    /// it dims under one. It is tapped()'s own two conditions read forwards:
    /// not while the screen is being edited, and an app that can be started --
    /// which is every app but a shadowed copy, now that one that has not been
    /// converted is converted by starting it. The shadowed copy is already
    /// drawn at half for saying so.
    private var responds: Bool {
        !editing && app.state != .shadowed
    }

    /// Whether the icon shakes: while the screen is being edited, in a style
    /// whose icons did.
    private var shaking: Bool { editing && look.jiggles }

    var body: some View {
        // The stage while there is one, the app's name the rest of the time.
        //
        // A home screen does this: an app still arriving has 「インストール中…」
        // under it where its name goes, and the name comes back the moment it
        // is there. The report asked for the same thing here, and the words
        // are the launch card's own -- see BuildStage, where the short forms
        // are and why they are shorter than the sentence the card shows.
        //
        // The ring over the icon is the other half of the same answer and was
        // already there. It says how far; this says what of.
        Tile(name: conversion?.stage.brief ?? app.title) {
            Button(action: tapped) {
                AppIcon(path: AppArtwork.best(for: app), side: look.icon,
                        gloss: !AppArtwork.prerendered(for: app))
                    // Dimmed as a whole, so that an icon which cannot be
                    // tapped does not look like one that can. An app waiting
                    // to be converted is not one of those -- a tap is what
                    // starts it -- so only the shadowed copy is dimmed.
                    .opacity(app.state == .shadowed ? 0.5 : 1)
                    .overlay {
                        if let conversion {
                            TileProgress(fraction: conversion.fraction, side: look.icon)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) { state }
            }
            .buttonStyle(IconPress(side: look.icon, responds: responds, look: look))
            .overlay(alignment: .topTrailing) { fresh }
            .overlay(alignment: .topLeading) { remove }
            // The icon's own rectangle and not the cell's, because the icon is
            // what the app appears to come out of and the cell is a column of
            // air with a name under it. Behind rather than over: a background
            // is measured against the same frame and takes no touch, where an
            // overlay over the whole target would have to be told not to.
            //
            // A preference and not a one-off read at the tap. What is wanted at
            // the far end of a session is where the icon is *then* -- the grid
            // re-lays out when the screen turns under a landscape app -- and
            // this is the mechanism that keeps saying so. Nothing redraws from
            // it: the model files it under the app's directory and only the
            // running app's entry is ever published.
            .background {
                GeometryReader { icon in
                    Color.clear.preference(key: IconFrame.self,
                                           value: icon.frame(in: .global))
                }
            }
            .onPreferenceChange(IconFrame.self) { measured($0) }
        }
        // Outside the button, and it has to be: a context menu attached to a
        // button installs an interaction that takes the touch before the
        // button sees it, and the button's own pressed state then never
        // becomes true -- the icon does not darken under the finger, the tap
        // still works, and nothing says why. Measured rather than reasoned
        // about: with the menu on the button the icon's brightness does not
        // move for the length of a nine-hundred-millisecond press; one level
        // out it drops for exactly as long as the finger is down.
        //
        // The long press therefore takes the name as well as the icon, which
        // is what the home screen does anyway -- it is the tap that is the
        // icon's alone, and that has not moved.
        //
        // The menu lifts this frame out as its preview and cuts the preview
        // to it, and the tile starts at the icon's top edge, where the badges
        // hang over. Lifted as it was, the New badge lost its top third. So
        // the frame the menu is given starts as high as a badge reaches, and
        // the same is taken back off outside it, so the grid lays out exactly
        // as before. Only the top: at the sides the cell's own margin, 9.5 on
        // a 57-point icon, already holds a badge out to its rim.
        .padding(.top, look.badgeReach)
        .contextMenu { actions() }
        .padding(.top, -look.badgeReach)
        // The whole tile, name and all, the way a springboard icon shook.
        // Outside everything that measures the icon: a rotation is drawn, not
        // laid out, and nothing is launched from a tile while it shakes.
        .rotationEffect(.degrees(shaking ? (leaning ? 1.6 : -1.6) : 0))
        .onAppear { jiggle(shaking) }
        .onChange(of: shaking) { jiggle($0) }
    }

    /// Starts the shake, or stops it.
    ///
    /// Each tile starts at a moment of its own, a fraction of a beat apart, so
    /// a screen of them shakes the way the old one did -- together, but not in
    /// step. Stopped with a short animation of its own, which is what takes
    /// the repeating one off the tile.
    private func jiggle(_ on: Bool) {
        if on {
            withAnimation(.easeInOut(duration: 0.13)
                              .repeatForever(autoreverses: true)
                              .delay(Double.random(in: 0..<0.13))) {
                leaning = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.1)) { leaning = false }
        }
    }

    /// Why this app will not run, in one corner-sized mark: another bundle
    /// holds this one's identifier, so it will not run at all. Gone while a
    /// conversion is drawing over the icon, which is a different thing to say
    /// and says it over the whole face.
    @ViewBuilder
    private var state: some View {
        if conversion == nil, app.state == .shadowed {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 20))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.gray)
                .offset(x: 5, y: 5)
        }
    }

    /// The mark an app nobody has started yet carries: top right, where every
    /// badge has always gone. See NewBadge. It used to be an arrow in the
    /// bottom corner that meant "tap to convert", and a person does not need
    /// to know about converting any more -- the tap starts the app, and the
    /// conversion is a stage of that start. What is left to say is that the
    /// app is new.
    ///
    /// Outside the Button, so the press does not dim it, and it takes no
    /// touch: the icon under it is the target.
    @ViewBuilder
    private var fresh: some View {
        if conversion == nil, app.state == .notLowered {
            NewBadge(look: look)
                .allowsHitTesting(false)
                .accessibilityLabel(Text("新しいアプリ"))
        }
    }

    /// The badge that takes an app away, while the screen is being edited.
    ///
    /// A grid has no edge to swipe from, so this is the only thing edit mode
    /// can put on a tile -- and without it 編集 would do nothing but reveal
    /// the ＋. Nothing is deleted here either: it goes to the same
    /// confirmation the menu reaches, which is the one that asks whether the
    /// save data goes too. Drawn in the style's own shape: see
    /// DeleteBadge.
    @ViewBuilder
    private var remove: some View {
        if editing {
            Button(action: delete) {
                DeleteBadge(look: look)
            }
            .buttonStyle(.plain)
        }
    }

    /// What the icon does, which is start the app.
    private func tapped() {
        // Not while the screen is being edited: somebody who pressed 編集
        // to remove an app and touched the wrong icon would be handed a whole
        // guest and a boot, with the screen they were editing gone behind it.
        // While that is on, the badge in the corner is what an icon is for,
        // and a tap on the icon does not end the editing either: a tap off
        // the icons does (TapOffTheIcons).
        //
        // Every app but a shadowed copy starts. One that has not been
        // converted is converted on the way: see LauncherModel.prepare.
        guard !editing, app.state != .shadowed else { return }
        launch()
    }
}

private struct AppIcon: View {
    let path: String?
    /// How big to draw it: the grid's, out of its HomeLook.
    let side: CGFloat
    /// Whether the artwork wants the style's gloss on it, which every icon did
    /// until iOS 7 unless its app said otherwise. Only drawn in a style that
    /// glosses: see AppArtwork.prerendered and ClassicGloss.
    var gloss = false
    /// The corner, the gloss and the shadow, which are the style's.
    @Environment(\.homeLook) private var look

    var body: some View {
        let shape = look.shape(side)
        Group {
            if let path, let image = UIImage(contentsOfFile: path) {
                Image(uiImage: image)
                    .resizable()
                    // Said rather than left to the default, because almost
                    // every one of these is being resampled: the artwork of
                    // 2011 is 57 or 114 pixels square and this row wants 168
                    // on a 3x phone, so what is drawn is an enlargement more
                    // often than not, and the cheap filter shows it.
                    .interpolation(.high)
                    .antialiased(true)
            } else {
                // The era's own placeholder shape, rather than a broken-image
                // glyph: an app with no artwork is still perfectly runnable.
                shape
                    .fill(.quaternary)
                    .overlay(Image(systemName: "app.dashed").foregroundStyle(.secondary))
            }
        }
        .frame(width: side, height: side)
        .overlay { if gloss && look.glosses { ClassicGloss(side: side) } }
        .clipShape(shape)
        // Set into the wallpaper with a soft shadow under it, the way the
        // springboard set its icons. Nothing under a modern one.
        .shadow(color: look.style == .classic ? .black.opacity(0.45) : .clear,
                radius: side * 0.03, y: side * 0.035)
    }
}

/// Which file in a bundle to draw as the app's icon.
///
/// The catalog already names one, and for a good half of these apps it is the
/// only one there is. What it cannot do is choose between two names: it reads
/// CFBundleIcons, CFBundleIconFiles and CFBundleIconFile in that order and
/// takes the first name that exists, preferring @3x to @2x to plain. That is
/// the right rule for the *variants of one name* and the wrong one for a list
/// of names, because nothing orders those by size. A list that reads
/// AppIcon29x29, AppIcon40x40, AppIcon57x57, AppIcon60x60 has a 58-pixel file
/// win while a 152-pixel AppIcon76x76@2x.png sits in the same directory.
///
/// So the answer is not "which one matches this screen" but "which one is
/// biggest", measured rather than read off the name. @3x did not exist until
/// 2014 and none of these bundles has one; an icon on the grid is 57 points
/// or more, which is 171 pixels or more on the phone this is for, and the
/// best many of them carry is 114.
/// Picking the largest is the only lever there is.
@MainActor
enum AppArtwork {
    /// One answer per bundle, kept for the life of the process. The scan below
    /// opens files and lists a directory of a thousand entries, and a SwiftUI
    /// grid asks its tiles for this on every pass.
    private static var chosen: [String: String?] = [:]

    static func best(for app: Ios32AppEntry) -> String? {
        // Keyed by when the bundle was last written as well as by where it is.
        // Adding an app that is already there replaces the directory rather
        // than editing it -- see addBundle -- so the same path can be a
        // different app a moment later, and it does not get to keep the icon
        // of the one before it. A stat per row per pass is nothing beside the
        // scan it saves.
        let written = (try? FileManager.default.attributesOfItem(atPath: app.directory))
            .flatMap { $0[.modificationDate] as? Date }?
            .timeIntervalSinceReferenceDate ?? 0
        let key = "\(app.directory)\n\(written)"
        if let known = chosen[key] { return known }
        let answer = pick(app)
        chosen[key] = answer
        return answer
    }

    /// Whether the app drew its own shine, and so asked not to be given iOS's.
    ///
    /// UIPrerenderedIcon, at the top of Info.plist or inside CFBundleIcons'
    /// primary icon, where the plists of iOS 5 and later moved it. iOS read
    /// both, and an app that says so is one whose artwork a second gloss
    /// would ruin: the flat ones are the ones that never said.
    ///
    /// Kept by the same key as `best`, for the same reason.
    private static var flat: [String: Bool] = [:]

    static func prerendered(for app: Ios32AppEntry) -> Bool {
        let written = (try? FileManager.default.attributesOfItem(atPath: app.directory))
            .flatMap { $0[.modificationDate] as? Date }?
            .timeIntervalSinceReferenceDate ?? 0
        let key = "\(app.directory)\n\(written)"
        if let known = flat[key] { return known }
        let info = plist(at: URL(fileURLWithPath: app.directory)
            .appendingPathComponent("Info.plist"))
        let primary = (info?["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"]
            as? [String: Any]
        let answer = said(info?["UIPrerenderedIcon"]) || said(primary?["UIPrerenderedIcon"])
        flat[key] = answer
        return answer
    }

    /// A plist's yes, in either of the two spellings plists of the era used:
    /// a real boolean, or a string that a hand-edited plist held instead.
    private static func said(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let text = value as? String { return ["YES", "TRUE", "1"].contains(text.uppercased()) }
        return false
    }

    private static func pick(_ app: Ios32AppEntry) -> String? {
        let directory = URL(fileURLWithPath: app.directory)
        var names: [String] = []
        let info = plist(at: directory.appendingPathComponent("Info.plist"))
        if let icons = info?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let listed = primary["CFBundleIconFiles"] as? [String] {
            names += listed
        }
        if let listed = info?["CFBundleIconFiles"] as? [String] { names += listed }
        if let one = info?["CFBundleIconFile"] as? String { names.append(one) }
        // What an app that names none is called, which is most of the early
        // ones: the convention was the name itself. Same list the runtime
        // falls back to, plus the sizes Apple asked for by name in 2010.
        names += ["Icon", "icon", "AppIcon", "Icon-72", "Icon-76", "Icon-60",
                  "Icon-Small", "Icon-Small-50", "iTunesArtwork"]

        var candidates: Set<String> = []
        // Whatever the catalog settled on, so this can only do better than it.
        if let already = app.iconFilePath { candidates.insert(already) }
        for name in names {
            let stem = name.lowercased().hasSuffix(".png")
                ? String(name.dropLast(4)) : name
            for scale in ["", "@2x", "@3x"] {
                let file = directory.appendingPathComponent(stem + scale + ".png")
                if FileManager.default.fileExists(atPath: file.path) {
                    candidates.insert(file.path)
                }
            }
            candidates.formUnion(family(of: stem, in: directory))
        }

        var best: (path: String, side: Int)?
        for path in candidates.sorted() {
            guard let size = measure(path) else {
                // Said rather than swallowed. Some artwork of this era is in
                // the PNG variant only Apple's own tools wrote, and an icon
                // that will not open is worth a line in the log rather than a
                // silently empty square.
                NSLog("ios32: could not read the icon %@", path)
                continue
            }
            // Square, near enough. A bundle is full of images with "icon" in
            // the name -- one staged app has sixty of them -- and none of the
            // ones that are not the app icon is square.
            let short = min(size.width, size.height), long = max(size.width, size.height)
            guard long > 0, Double(short) / Double(long) > 0.9 else { continue }
            if best == nil || short > best!.side { best = (path, short) }
        }
        return best?.path ?? app.iconFilePath
    }

    /// The rest of one asset's family: Xcode writes AppIcon29x29.png beside
    /// AppIcon76x76@2x.png out of a single icon set, and the plist lists them
    /// one by one in no useful order. Given a name of that shape, the others
    /// beside it are the same artwork at every size it was exported in -- so
    /// they are the same picture and the largest of them is free.
    private static func family(of stem: String, in directory: URL) -> [String] {
        guard let sized = stem.range(of: #"\d+x\d+$"#, options: .regularExpression)
        else { return [] }
        let base = String(stem[stem.startIndex..<sized.lowerBound])
        // Long enough to be a name rather than a prefix everything shares. A
        // stem that is only its size leaves nothing here, and so does one whose
        // name is a letter or two -- both would match half the bundle.
        guard base.count >= 3 else { return [] }
        let names = (try? FileManager.default
            .contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { $0.hasPrefix(base) && $0.lowercased().hasSuffix(".png") }
            .map { directory.appendingPathComponent($0).path }
    }

    /// How big the picture in a file is, without decoding it.
    private static func measure(_ path: String) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(
                  URL(fileURLWithPath: path) as CFURL, nil),
              let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                  as? [CFString: Any],
              let width = about[kCGImagePropertyPixelWidth] as? Int,
              let height = about[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    private static func plist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil))
            as? [String: Any]
    }
}
