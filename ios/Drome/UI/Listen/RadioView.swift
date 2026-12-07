import SwiftUI

/// Internet radio stations saved in Navidrome.
struct RadioView: View {
    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent
    @State private var showAdd = false
    @State private var actionError: String?
    @State private var pendingDelete: InternetRadioStation?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let station = radio.current {
                    onAirCard(station)
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, DromeTheme.Space.lg)
                }

                if let error = radio.errorMessage ?? actionError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, 8)
                }

                if radio.stations.isEmpty {
                    if radio.isLoadingStations {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 80)
                    } else {
                        emptyState
                    }
                } else {
                    let recent = radio.recentStations
                    if !recent.isEmpty {
                        recentRail(recent)
                    }
                    stationList
                }
            }
            .padding(.bottom, DromeTheme.Space.xl)
        }
        .refreshable { await radio.refreshStations() }
        .navigationTitle("Radio")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    RadioFinderView()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Find stations")
                .accessibilityIdentifier("drome.radio.find")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add station")
            }
        }
        .sheet(isPresented: $showAdd) {
            AddRadioStationSheet()
                .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            "Delete \(pendingDelete?.name ?? "station")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                guard let station = pendingDelete else { return }
                Task {
                    do {
                        try await radio.deleteStation(station)
                        actionError = nil
                    } catch {
                        actionError = "Couldn't delete: \(error.localizedDescription) (Navidrome only lets admins edit stations.)"
                    }
                }
            }
        } message: {
            Text("This removes it from Navidrome for everyone on the server.")
        }
        .task {
            if radio.stations.isEmpty { await radio.refreshStations() }
        }
    }

    // MARK: On air

    private func onAirCard(_ station: InternetRadioStation) -> some View {
        HStack(spacing: 14) {
            StationTile(monogram: station.monogram, cornerRadius: DromeTheme.Radius.md)
                .frame(width: 84, height: 84)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    LiveBadge()
                    Text("ON AIR")
                        .font(DromeTheme.overlineFont)
                        .foregroundStyle(DromeTheme.muted)
                }
                Text(station.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(radio.streamTitle ?? (radio.isBuffering ? "Tuning in…" : (radio.isPlaying ? "Live" : "Paused")))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Button {
                radio.playPause()
            } label: {
                ZStack {
                    Circle().fill(accent).frame(width: 52, height: 52)
                    if radio.isBuffering && !radio.isPlaying {
                        ProgressView().tint(DromeTheme.contrastingInk(on: accent))
                    } else {
                        Image(systemName: radio.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                            .offset(x: radio.isPlaying ? 0 : 2)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(radio.isPlaying ? "Pause radio" : "Play radio")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
            .fill(DromeTheme.elevated))
    }

    // MARK: Recent

    private func recentRail(_ stations: [InternetRadioStation]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Recently Played")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DromeTheme.Space.rail) {
                    ForEach(stations) { station in
                        Button {
                            radio.play(station)
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                StationTile(monogram: station.monogram)
                                    .frame(width: 120, height: 120)
                                Text(station.name)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .frame(width: 120, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    // MARK: All stations

    private var stationList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Stations")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)
                .padding(.bottom, 6)
            ForEach(radio.stations) { station in
                let current = radio.current?.id == station.id
                Button {
                    if current { radio.playPause() } else { radio.play(station) }
                } label: {
                    HStack(spacing: 12) {
                        StationTile(monogram: station.monogram, cornerRadius: 6)
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(station.name)
                                .font(DromeTheme.rowTitle)
                                .foregroundStyle(current ? accent : .primary)
                                .lineLimit(1)
                            Text(station.homePageURL?.host ?? station.streamURL?.host ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if current && radio.isPlaying {
                            Image(systemName: "waveform")
                                .foregroundStyle(accent)
                                .symbolEffect(.variableColor.iterative, isActive: true)
                        }
                    }
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if let home = station.homePageURL {
                        Link(destination: home) {
                            Label("Open Website", systemImage: "safari")
                        }
                    }
                    Button(role: .destructive) {
                        pendingDelete = station
                    } label: {
                        Label("Delete Station", systemImage: "trash")
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text("No Stations Yet")
                .font(.title2.weight(.bold))
            Text("Search the station directory, or tap + to add one by its stream address. Stations are saved in Navidrome and shared with everyone on your server.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            NavigationLink {
                RadioFinderView()
            } label: {
                Label("Find Stations", systemImage: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(accent))
            }
            .buttonStyle(.plain)
            if let error = radio.stationsError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red.opacity(0.85))
                    .padding(.horizontal, 32)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }
}

/// Add a station to Navidrome (admin accounts only).
struct AddRadioStationSheet: View {
    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var stream = ""
    @State private var homePage = ""
    @State private var saving = false
    @State private var error: String?

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && URL(string: stream.trimmingCharacters(in: .whitespaces))?.scheme?.hasPrefix("http") == true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("Stream URL (https://…)", text: $stream)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Website (optional)", text: $homePage)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("Direct streams, .pls and .m3u links all work. Navidrome only lets admin accounts add stations.")
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("Add Station")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Save") { save() }.disabled(!canSave)
                    }
                }
            }
        }
    }

    private func save() {
        saving = true
        error = nil
        Task {
            do {
                try await radio.addStation(
                    name: name.trimmingCharacters(in: .whitespaces),
                    streamURL: stream.trimmingCharacters(in: .whitespaces),
                    homePage: homePage.trimmingCharacters(in: .whitespaces))
                dismiss()
            } catch {
                self.error = "Couldn't add the station: \(error.localizedDescription)"
            }
            saving = false
        }
    }
}

/// Full-screen-ish radio player (sheet).
struct RadioNowPlayingView: View {
    @EnvironmentObject private var radio: RadioPlayer
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @State private var showOutput = false

    var body: some View {
        VStack(spacing: 24) {
            Capsule()
                .fill(Color.white.opacity(0.4))
                .frame(width: 36, height: 5)
                .padding(.top, 10)
            Spacer(minLength: 0)
            if let station = radio.current {
                StationTile(monogram: station.monogram, cornerRadius: 18)
                    .frame(width: 240, height: 240)
                    .shadow(color: accent.opacity(0.35), radius: 30, y: 12)
                    .scaleEffect(radio.isPlaying ? 1 : 0.94)
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: radio.isPlaying)
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        LiveBadge()
                        Text(station.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(radio.streamTitle ?? station.name)
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 28)
                        .contentTransition(.opacity)
                        .animation(.easeInOut, value: radio.streamTitle)
                    if radio.isBuffering && !radio.isPlaying {
                        Text("Tuning in…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 40) {
                Button {
                    radio.stop()
                    dismiss()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.title2)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("Stop")
                Button {
                    radio.playPause()
                } label: {
                    ZStack {
                        Circle().fill(Color.white).frame(width: 76, height: 76)
                        Image(systemName: radio.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.black)
                            .offset(x: radio.isPlaying ? 0 : 2)
                    }
                }
                .accessibilityLabel(radio.isPlaying ? "Pause" : "Play")
                Button {
                    showOutput = true
                } label: {
                    Image(systemName: "airplayaudio")
                        .font(.title2)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("Audio output")
            }
            .foregroundStyle(.white)
            .buttonStyle(.plain)
            .padding(.bottom, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(colors: [accent.opacity(0.35), DromeTheme.background],
                           startPoint: .top, endPoint: .center)
                .ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showOutput) {
            AudioOutputSheet()
                .environmentObject(session)
                .presentationDetents([.medium, .large])
        }
        .onChange(of: radio.current?.id) { _, id in
            if id == nil { dismiss() }
        }
    }
}
