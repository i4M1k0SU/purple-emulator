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
        if model.answersForPayments {
            paymentsSection
        }
        quarantineSection
        displaySection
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
    private static var executionTitle: String { "実行方式".localised }
    private static var rendererTitle: String { "描画方式".localised }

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

    /// JIT / インタプリタ: the person's choice where the row lets it be
    /// chosen, and インタプリタ, greyed, where it does not -- which is the
    /// engine every launch runs in until the JIT is ready (effectiveEngine),
    /// so the picker shows what is true rather than what was chosen.
    ///
    /// Through choose() rather than through $model.engine where it can be
    /// changed, for the reason rendererSection gives.
    private func enginePicker(_ row: JitState.Row) -> some View {
        Picker("エンジン".localised,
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
            Picker("画面サイズ".localised,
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
            // SettingsModel.onTabletScreen.
            if model.onTabletScreen {
                let optimised = Binding(get: { model.padOptimised },
                                        set: { model.choose(padOptimised: $0) })
                Group {
                    if model.isPad {
                        Toggle("iPhoneアプリをiPadに最適化".localised, isOn: optimised)
                    } else {
                        Toggle("iPhoneアプリを開いた画面に最適化".localised, isOn: optimised)
                    }
                }
                .disabled(model.screen != .automatic)
            } else {
                Toggle("画面を広く使う".localised,
                       isOn: Binding(get: { model.expanded },
                                     set: { model.choose(expanded: $0) }))
                    .disabled(model.screen != .automatic)
            }
        } header: {
            Text("画面サイズ".localised)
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
                + "アプリによっては表示が崩れることがあります。"
            let pad: String =
                "「iPhoneアプリをiPadに最適化」は、iPhone の画面ではなく"
                + "この iPad の画面サイズをアプリに伝えます。"
            let open: String =
                "「iPhoneアプリを開いた画面に最適化」は、iPhone の画面ではなく"
                + "開いた画面の大きさをアプリに伝えます。"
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
            Picker("音声の実装".localised,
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
            Text("音声の実装".localised)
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
            Text("音声バッファ".localised)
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

    /// What a guest's request to vibrate becomes.
    private var hapticsSection: some View {
        Section {
            Picker("振動".localised,
                   selection: Binding(get: { model.haptics },
                                      set: { model.choose(haptics: $0) })) {
                ForEach(Haptics.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("振動".localised)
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
    /// allowed. See paymentsAllowed on the model. Not on the add-on's page,
    /// where a purchase can be made and the switch for it is another.
    private var paymentsSection: some View {
        Section {
            Toggle("課金を有効化".localised,
                   isOn: Binding(get: { model.paymentsAllowed },
                                 set: { model.choose(paymentsAllowed: $0) }))
        } header: {
            Text("アプリ内課金".localised)
        } footer: {
            // Says last that nothing can be bought either way, so that the
            // switch is not read as one that turns purchases on.
            let sentence: String =
                "「オフ」にすると、アプリ内課金は無効として振る舞います。"
                + "オフで動かないアプリがあるときのみ、「オン」に切り替えてください。"
                + "どちらの設定であっても購入はできません。"
            Text(sentence.localised)
        }
    }

    /// How long freed guest memory is kept out of circulation.
    private var quarantineSection: some View {
        Section {
            Picker("メモリの遅延再利用".localised,
                   selection: Binding(get: { model.quarantine },
                                      set: { model.choose(quarantine: $0) })) {
                // By the case, for the reason audioBackendSection gives:
                // these saved numbers, 1 and 2, are not the positions either.
                ForEach(Quarantine.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("メモリの遅延再利用".localised)
        } footer: {
            let sentence: String =
                "解放されたメモリをすぐに使い回さず確保しておくサイズです。"
                + "当時のアプリには、解放したはずの場所に書き込む挙動をするものがあります。"
                + "多いほど安全ですが、その分メモリを消費します。"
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
            Toggle("システム情報を表示".localised,
                   isOn: Binding(get: { model.showSystemInfo },
                                 set: { model.choose(showSystemInfo: $0) }))
        } header: {
            Text("ディスプレイ".localised)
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
            Button("規定値に戻す".localised) { model.resetSettings() }
                .disabled(model.settingsAreDefault)
        } footer: {
            Text("すべての設定を初期状態に戻します。".localised)
        }
    }
}
