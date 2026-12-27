import SwiftUI

/// The launcher's settings as a person sees them: the sections of its list,
/// from the engine to the display.
///
/// Two screens have them. The launcher's puts them in its list with what is
/// about the app after them (LauncherView.settings), and the add-on's page in
/// the Settings app in one with the switch that is its own
/// (tweak/settings/PurpleAddonSettings.swift). There the main bundle is the Settings app's,
/// which has none of these words: every one of them goes through `localised`,
/// a literal too, and none is left to a LocalizedStringKey.
///
/// One property per section rather than one long body. Not a matter of
/// taste: at five sections the Swift type checker gave this up as too big
/// to solve, and the error it gives for that names no line inside the part
/// that broke it. A section is also the unit a reader wants -- each is one
/// setting, its heading and the paragraph that says what it is for.
struct SettingsSections<Waiting: View>: View {
    @ObservedObject var model: SettingsModel
    /// What is under the engine's picker while the JIT waits for a debugger:
    /// the launcher's to give, which is what can open the app that attaches.
    @ViewBuilder let waiting: Waiting

    var body: some View {
        // "How apps run" is a section only where there is an engine to
        // choose or one waiting for a debugger -- never in a build
        // without the JIT -- and "How apps draw" comes directly after it, or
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
        if model.answersForPayments {
            paymentsSection
        }
        quarantineSection
        displaySection
    }

    /// The two sections' names, each written once.
    ///
    /// "How apps run" heads its section in both of the shapes it has. "How apps draw" is
    /// the heading of its section and the label of its picker too: with one
    /// picker the heading is the only label it shows -- a segmented picker in
    /// a list shows none of its own -- and every other section on this screen
    /// is named after its control. The name pairs with "How apps run", the section
    /// over it where there is one, and its Japanese with that one's. Renaming it
    /// is this one line and its key in Localizable.xcstrings.
    private static var executionTitle: String { "How apps run".localised }
    private static var rendererTitle: String { "How apps draw".localised }

    /// Which engine runs the guest's code.
    ///
    /// The section is there only where it chooses something, or will. A
    /// control that changes nothing is worse than no control, because a
    /// person who suspects the emulator will reach for it first -- which is
    /// why the picker was gone for as long as its other half was a
    /// recompiler no app carried code for. So: the picker where this
    /// process's JIT is ready; the same picker held at Interpreter and not to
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
                    "“JIT” runs the app while turning its code into machine code. It runs faster "
                    + "than the interpreter, with less load on the CPU."
                Text(sentence.localised)
            }
        case .waiting:
#if IOS32_JIT
            Section {
                enginePicker(model.jitState.row)
                waiting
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

    /// JIT / Interpreter: the person's choice where the row lets it be
    /// chosen, and Interpreter, greyed, where it does not -- which is the
    /// engine every launch runs in until the JIT is ready (effectiveEngine),
    /// so the picker shows what is true rather than what was chosen.
    ///
    /// Through choose() rather than through $model.engine where it can be
    /// changed, for the reason rendererSection gives.
    private func enginePicker(_ row: JitState.Row) -> some View {
        Picker("Engine".localised,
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
    /// A section of its own, directly under "How apps run" where that section is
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
                "“Metal” turns the app’s OpenGL ES calls into Metal calls. If something is drawn "
                + "wrongly, try “OpenGL ES”."
            Text(sentence.localised)
        }
    }

    /// Where the guest's picture lands on a display it was never drawn for.
    private var screenSection: some View {
        Section {
            Picker("Screen size".localised,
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
            // Only alongside Automatic, either way. A 3:2 frame is a shape rather
            // than a size, and a size has nothing to say about a shape -- so
            // the switch is shown regardless and answerable only where it
            // means something.
            //
            // The tablet's switch on an open iPhone Duo as well, under its own
            // name: the decision is the iPad's, and the device is not one. See
            // SettingsModel.onTabletScreen.
            if model.onTabletScreen {
                let optimised = Binding(get: { model.padOptimised },
                                        set: { model.choose(padOptimised: $0) })
                Group {
                    if model.isPad {
                        Toggle("Optimise iPhone apps for iPad".localised, isOn: optimised)
                    } else {
                        Toggle("Optimise iPhone apps for the open screen".localised, isOn: optimised)
                    }
                }
                .disabled(model.screen != .automatic)
            } else {
                Toggle("Use the whole screen".localised,
                       isOn: Binding(get: { model.expanded },
                                     set: { model.choose(expanded: $0) }))
                    .disabled(model.screen != .automatic)
            }
        } header: {
            Text("Screen size".localised)
        } footer: {
            // Says what each answer does, and then what the switch beside
            // them does -- including that it can break an app, because it
            // tells an app of 2011 a screen no device of its day had.
            // Assembled into a `let` first: written inline, the concatenation
            // and the modifier together are more than the type checker will
            // take in one expression.
            let common: String =
                "“Automatic” shows the app in all of the display it can use. “3:2” reproduces "
                + "the screen of the iPhones up to iPhone 4S. "
            let phone: String =
                "“Use the whole screen” tells an app this device’s screen size. The app is shown "
                + "as large as it can be, but some apps may not display correctly."
            let pad: String =
                "“Optimise iPhone apps for iPad” tells an app this iPad’s screen size instead of "
                + "an iPhone’s."
            let open: String =
                "“Optimise iPhone apps for the open screen” tells an app the open screen’s size "
                + "instead of an iPhone’s."
            let mine = model.onTabletScreen ? (model.isPad ? pad : open) : phone
            Text(common.localised + mine.localised)
        }
    }

    /// Which implementation answers the guest's OpenAL calls.
    ///
    /// AVAudioEngine first and OpenAL second, the order AudioBackend's cases
    /// are in, with OpenAL the default all the same. See AudioBackend.
    private var audioBackendSection: some View {
        Section {
            Picker("Audio implementation".localised,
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
            // Named for what it does, as "Audio buffer" below is: the footers
            // say which sound each of the two is about -- the effects here,
            // the music and the films there -- so that the pair do not read
            // as one setting split in half.
            Text("Audio implementation".localised)
        } footer: {
            // Says what it chooses, what the first answer does, and which is
            // the one to go back to: OpenAL is the default and works, and
            // whether the replacement is as good is the question this switch
            // exists to let somebody answer.
            let sentence: String =
                "Chooses what plays sound effects. “AVAudioEngine” turns the app’s OpenAL calls "
                + "into AVAudioEngine calls. If something sounds wrong, try “OpenAL”."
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
                Text("Audio buffer".localised)
                Spacer()
                Text("\(model.audio) ms").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(model.audio) },
                                  set: { model.choose(audio: Int($0)) }),
                   in: Double(AudioDepth.minimum)...Double(AudioDepth.maximum),
                   step: Double(AudioDepth.step))
        } header: {
            Text("Audio buffer".localised)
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
                "Sets the buffer for music and the sound of video. A larger buffer breaks up "
                + "less but is heard later; a smaller one is heard sooner but may break up."
            Text(sentence.localised)
        }
    }

    /// What a guest's request to vibrate becomes.
    private var hapticsSection: some View {
        Section {
            Picker("Haptics".localised,
                   selection: Binding(get: { model.haptics },
                                      set: { model.choose(haptics: $0) })) {
                ForEach(Haptics.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Haptics".localised)
        } footer: {
            let sentence: String =
                "Apps of this era sometimes buzz the vibration motor for a moment as feedback. "
                + "“Vibration” keeps to what they did. “Taptic” gives the feedback with the "
                + "Taptic Engine instead of the motor."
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
            // Says when Automatic is the bundled one, which the log says too, with
            // the function that decided it.
            let sentence: String =
                "The library apps read XML with. “Automatic” uses this device’s libxml2, except "
                + "in an app that calls a function it cannot handle, which gets the bundled "
                + "libxml2. “Bundled” always uses the bundled libxml2. If an app has trouble "
                + "reading XML, try “Bundled”."
            Text(sentence.localised)
        }
    }

    /// What a guest's StoreKit says when it asks whether purchases are
    /// allowed. See paymentsAllowed on the model. Not on the add-on's page,
    /// where a purchase can be made and the switch for it is another.
    private var paymentsSection: some View {
        Section {
            Toggle("Enable Purchases".localised,
                   isOn: Binding(get: { model.paymentsAllowed },
                                 set: { model.choose(paymentsAllowed: $0) }))
        } header: {
            Text("In-App Purchases".localised)
        } footer: {
            // Says last that nothing can be bought either way, so that the
            // switch is not read as one that turns purchases on.
            let sentence: String =
                "Off, apps are told In-App Purchases are turned off. Turn it on only for an app "
                + "that does not run while it is off. Nothing can be bought either way."
            Text(sentence.localised)
        }
    }

    /// How long freed guest memory is kept out of circulation.
    private var quarantineSection: some View {
        Section {
            Picker("Delayed memory reuse".localised,
                   selection: Binding(get: { model.quarantine },
                                      set: { model.choose(quarantine: $0) })) {
                // By the case, for the reason audioBackendSection gives:
                // these saved numbers, 1 and 2, are not the positions either.
                ForEach(Quarantine.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Delayed memory reuse".localised)
        } footer: {
            let sentence: String =
                "How much freed memory is held back rather than handed straight out again. Some "
                + "apps of this era write into memory they have already released. More is safer, "
                + "and uses that much more memory."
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
            Toggle("Show system information".localised,
                   isOn: Binding(get: { model.showSystemInfo },
                                 set: { model.choose(showSystemInfo: $0) }))
        } header: {
            Text("Display".localised)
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
                "On, FPS, CPU usage and GPU usage are shown over the app. CPU usage counts one "
                + "core as 100%, so it goes past 100% when several cores are in use. GPU usage is "
                + "shown only when the renderer is Metal."
            Text(counter.localised)
        }
    }
}

/// Everything back to what it ships as.
///
/// At the bottom, because it is the way out rather than a setting: two of
/// the sections above are diagnostics, and somebody who has been switching
/// them to find where a symptom comes from wants one move back to the
/// shipped configuration rather than to remember which of five they moved.
/// Disabled while nothing has moved, which is also how it says so.
struct SettingsReset: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Section {
            Button("Reset to defaults".localised) { model.resetSettings() }
                .disabled(model.settingsAreDefault)
        } footer: {
            Text("Returns every setting to how it ships.".localised)
        }
    }
}
