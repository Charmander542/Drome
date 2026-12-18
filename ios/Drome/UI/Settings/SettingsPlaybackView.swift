import SwiftUI

/// SubSonify-style Playback page: Autoplay, Transitions, Equalizer, ReplayGain.
struct SettingsPlaybackView: View {
    @EnvironmentObject private var player: PlayerEngine

    var openEqualizer: () -> Void

    @State private var mixMode = AudioFXPreferences.mixTransitionMode
    @State private var crossfade = AudioFXPreferences.crossfadeSeconds
    @State private var cleanMode = CleanMode.level
    @EnvironmentObject private var session: AppSession

    var body: some View {
        List {
            Section {
                Toggle(isOn: $player.autoplayEnabled) {
                    Text("Autoplay")
                }
                .tint(DromeTheme.accent)
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Mix transitions")
                        .font(.body.weight(.semibold))
                    Text(mixMode.detail)
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    Picker("Mix transitions", selection: $mixMode) {
                        ForEach(AudioFXPreferences.MixTransitionMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: mixMode) { _, mode in
                        AudioFXPreferences.mixTransitionMode = mode
                        crossfade = AudioFXPreferences.crossfadeSeconds
                    }

                    if mixMode != .off {
                        Picker("Length", selection: $crossfade) {
                            Text("3s").tag(3)
                            Text("6s").tag(6)
                            Text("9s").tag(9)
                            Text("12s").tag(12)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: crossfade) { _, seconds in
                            AudioFXPreferences.crossfadeSeconds = seconds
                            if mixMode == .off {
                                mixMode = .soft
                                AudioFXPreferences.mixTransitionMode = .soft
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Transitions")
            } footer: {
                Text("Same-album tracks stay gapless. Soft and beat-aligned overlap two players (outgoing fades out while the next fades in); beat-aligned also snaps length to an energy-estimated beat grid.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Button(action: openEqualizer) {
                    HStack {
                        Text("Equalizer")
                            .foregroundStyle(.white)
                        Spacer()
                        Text(AudioFXPreferences.equalizerEnabled ? "On" : "Flat")
                            .foregroundStyle(DromeTheme.muted)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.28))
                    }
                }
                .buttonStyle(.borderless)
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Picker(selection: Binding(
                    get: { AudioFXPreferences.replayGainEnabled },
                    set: { AudioFXPreferences.replayGainEnabled = $0 }
                )) {
                    Text("Off").tag(false)
                    Text("On").tag(true)
                } label: {
                    Text("ReplayGain")
                }
                .pickerStyle(.menu)
            } footer: {
                Text("Uses loudness tags from your server when present; otherwise a gentle fallback. An album played in order is levelled as a whole.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Lyrics output lag")
                        Spacer()
                        Text("\(LyricsPreferences.routeLagMs) ms")
                            .foregroundStyle(DromeTheme.muted)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(LyricsPreferences.routeLagMs) },
                            set: { LyricsPreferences.routeLagMs = Int($0.rounded()) }
                        ),
                        in: 0...500,
                        step: 10
                    )
                    .tint(DromeTheme.accent)
                }
            } header: {
                Text("Lyrics")
            } footer: {
                Text("If word highlights lead the vocal on Bluetooth speakers or a TV, raise this. AirPods usually stay at 0 — the playhead already includes that route delay. Per-song fine-tuning lives on the lyrics sheet (tap Align, then the line you’re hearing).")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Picker(selection: Binding<CleanModeLevel>(
                    get: { cleanMode },
                    set: { chosen in chooseCleanMode(chosen) }
                )) {
                    ForEach(CleanModeLevel.allCases) { level in
                        Text(level.title).tag(level)
                    }
                } label: {
                    Text("Clean mode")
                }
            } footer: {
                Text(cleanModeFooter)
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Toggle(isOn: Binding(
                    get: { PlaybackPreferences.skipLowRatedEverywhere },
                    set: { PlaybackPreferences.skipLowRatedEverywhere = $0 }
                )) {
                    Text("Skip low-rated songs")
                }
                .tint(DromeTheme.accent)

                Picker(selection: Binding(
                    get: { player.shuffleMode },
                    set: { player.shuffleMode = $0 }
                )) {
                    Text("Off").tag(ShuffleMode.off)
                    Text("Smart").tag(ShuffleMode.smart)
                    Text("Random").tag(ShuffleMode.random)
                } label: {
                    Text("Shuffle")
                }

                Picker(selection: Binding(
                    get: { StationSteeringStore.current },
                    set: { StationSteeringStore.current = $0 }
                )) {
                    ForEach(StationSteering.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    Text("Station steering")
                }

                Picker(selection: Binding(
                    get: { Int(PlaybackPreferences.autoplayRecencyHours) },
                    set: { PlaybackPreferences.autoplayRecencyHours = Double($0) }
                )) {
                    Text("24 hours").tag(24)
                    Text("3 days").tag(72)
                    Text("7 days").tag(168)
                    Text("30 days").tag(720)
                } label: {
                    Text("Autoplay recency")
                }
            } header: {
                Text("Queue")
            } footer: {
                Text("Skip low-rated does not apply while playing Out of Rotation or a playlist marked out of rotation — Shuffle and Keep Playing stay in that playlist.")
            }
            .listRowBackground(DromeTheme.elevated)
        }
        .settingsListPage()
        .navigationTitle("Playback")
        .onAppear {
            cleanMode = CleanMode.level
            mixMode = AudioFXPreferences.mixTransitionMode
            crossfade = AudioFXPreferences.crossfadeSeconds
        }
    }

    private func chooseCleanMode(_ chosen: CleanModeLevel) {
        cleanMode = chosen
        CleanMode.level = chosen
        CleanMode.refreshIfNeeded(session.wishlist, force: true)
    }

    private var cleanModeFooter: String {
        switch cleanMode {
        case .off:
            return "Lyrics and songs as they are."
        case .hideWords:
            return "Swear words in lyrics and Karaoke show as ****. Every song still plays."
        case .skipExplicit:
            return "Swear words are hidden, and songs whose lyrics have them are skipped in albums, playlists, mixes and shuffle. A song you tap yourself still plays. Songs without lyrics can't be checked."
        }
    }
}
