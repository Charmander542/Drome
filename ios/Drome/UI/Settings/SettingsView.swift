import SwiftUI

/// SubSonify-inspired settings hub: large title, confirm/Done, Server card, then
/// green-icon rows that push into focused sub-pages (Playback, Streaming, …).
struct SettingsView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var downloads: DownloadManager
    @ObservedObject private var accentStore = AccentStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var path = NavigationPath()
    @State private var showAccounts = false
    @State private var listeningPreview: ListeningStats = .empty

    enum Route: Hashable {
        case playback
        case streaming
        case appearance
        case madeForYou
        case siriShortcuts
        case librarySync
        case listeningStats
        case appleWatch
        case connections
        case homeNetwork
        case downloads
        case diagnostics
        case tvPairing
        case connect
        case equalizer
        case housemates
        case concerts
    }

    private var appVersionLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        if let build { return "\(version) · build \(build)" }
        return version
    }

    private static var featureLine: String {
        #if os(macOS)
        "Offline · Discover · Menu bar player"
        #else
        "Offline · Discover · CarPlay · Watch"
        #endif
    }

    /// The Mac has no Siri shortcuts to set up.
    private static var showsSiriRow: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }

    /// The Watch app pairs with an iPhone only.
    private static var showsWatchRow: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    private var homeNetworkLabel: String {
        if let home = session.account.homeURL {
            return home.host ?? home.absoluteString
        }
        return "Off"
    }

    private var listeningSubtitle: String {
        if listeningPreview.isEmpty { return "Hours, plays, and your top five" }
        let hours = listeningPreview.hoursListened
        let hoursText = hours >= 10
            ? String(format: "%.0f h", hours.rounded())
            : (hours >= 1 ? String(format: "%.1f h", hours) : "\(max(0, listeningPreview.totalSeconds / 60))m")
        return "\(hoursText) · \(listeningPreview.totalPlays) plays · \(listeningPreview.activeDays) days"
    }

    var body: some View {
        NavigationStack(path: $path) {
            hub
                .navigationDestination(for: Route.self) { route in
                    destination(for: route)
                }
        }
        .tint(accentStore.color)
        .sheet(isPresented: $showAccounts) {
            AccountSwitcherSheet().environmentObject(env)
        }
        .preferredColorScheme(.dark)
        .task { refreshListeningPreview() }
    }

    // MARK: - Hub

    private var hub: some View {
        List {
            titleRow
            brandCard
            serverSection
            featuresSection
            aboutSection
            versionFooter
        }
        .settingsListPage()
        .navigationTitle("Settings")
        .settingsNavChrome()
        // No bar on the hub: it only held a Done check, and the sheet already
        // closes with a swipe down — so the "Settings" title starts at the top.
        // Pushed pages keep their bar for Back.
        .toolbar(.hidden, for: .navigationBar)
        .accessibilityIdentifier("drome.settings.screen")
    }

    private var titleRow: some View {
        Text("Settings")
            .font(.largeTitle.weight(.bold))
            .foregroundStyle(.white)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .padding(.bottom, 2)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 8, trailing: 4))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .accessibilityAddTraits(.isHeader)
    }

    /// Identity only — feature tour lives under About so it isn’t one tap away.
    private var brandCard: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Boop")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                Text(Self.featureLine)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowBackground(DromeTheme.elevated)
            .accessibilityElement(children: .combine)
        }
    }

    private var serverSection: some View {
        Section {
            settingsValueRow("Server", value: "Navidrome")
            settingsValueRow(
                "Host",
                value: session.account.serverURL.host ?? session.account.serverURL.absoluteString)
            settingsValueRow("Username", value: session.account.username)

            Button {
                path.append(Route.homeNetwork)
            } label: {
                if dynamicTypeSize.isAccessibilitySize {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Home network")
                                .foregroundStyle(DromeTheme.accent)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(homeNetworkLabel)
                                .foregroundStyle(DromeTheme.muted)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.28))
                    }
                } else {
                    HStack {
                        Text("Home network")
                            .foregroundStyle(DromeTheme.accent)
                        Spacer()
                        Text(homeNetworkLabel)
                            .foregroundStyle(DromeTheme.muted)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.28))
                    }
                }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Server")
        }
        .listRowBackground(DromeTheme.elevated)
    }

    private var featuresSection: some View {
        Section {
            settingsLink(
                title: "Playback",
                systemImage: "play.circle",
                route: .playback)
            settingsLink(
                title: "Streaming & Downloads",
                systemImage: "dot.radiowaves.left.and.right",
                route: .streaming,
                accessibilityId: "drome.settings.tile.downloads")
            settingsLink(
                title: "Made for you",
                systemImage: "sparkles",
                route: .madeForYou,
                subtitle: session.wishlist != nil ? "Your taste, Daily Mixes, New Picks" : "Your taste, time of day, Daily Mixes",
                accessibilityId: "drome.settings.made-for-you")
            settingsLink(
                title: "Concerts",
                systemImage: "ticket",
                route: .concerts,
                subtitle: "Ticketmaster key for shows near you",
                accessibilityId: "drome.settings.concerts")
            settingsLink(
                title: "Appearance",
                systemImage: "paintbrush",
                route: .appearance)
            if Self.showsSiriRow {
                settingsLink(
                    title: "Siri & Shortcuts",
                    systemImage: "waveform",
                    route: .siriShortcuts,
                    subtitle: "Play vibes, playlists, and liked songs",
                    accessibilityId: "drome.settings.siri")
            }
            settingsLink(
                title: "Library sync",
                systemImage: "arrow.triangle.2.circlepath",
                route: .librarySync,
                accessibilityId: "drome.settings.tile.scan")
            settingsLink(
                title: "Your listening",
                systemImage: "chart.bar",
                route: .listeningStats,
                subtitle: listeningSubtitle,
                accessibilityId: "drome.settings.listening")
            if Self.showsWatchRow {
                settingsLink(
                    title: "Apple Watch",
                    systemImage: "applewatch",
                    route: .appleWatch)
            }
            settingsLink(
                title: "Connections",
                systemImage: "hifispeaker.2",
                route: .connections,
                accessibilityId: "drome.settings.tile.connect")
        }
        .listRowBackground(DromeTheme.elevated)
    }

    private var aboutSection: some View {
        Section {
            Button {
                path.append(Route.diagnostics)
            } label: {
                settingsIconLabel(title: "Diagnostics", systemImage: "ladybug")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("drome.settings.tile.diagnostics")

            Button {
                showAccounts = true
            } label: {
                settingsIconLabel(title: "Switch account", systemImage: "person.2")
            }
            .buttonStyle(.borderless)

            #if os(iOS)
            Button {
                OnboardingPresenter.replay()
                dismiss()
            } label: {
                settingsIconLabel(title: "Replay feature tour", systemImage: nil)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("drome.settings.replay-onboarding")
            #endif

            Button("Sign Out", role: .destructive) {
                env.signOut()
                dismiss()
            }
        } header: {
            Text("About")
        }
        .listRowBackground(DromeTheme.elevated)
    }

    private var versionFooter: some View {
        Text(appVersionLabel)
            .font(.footnote)
            .foregroundStyle(DromeTheme.muted)
            .frame(maxWidth: .infinity)
            .listRowInsets(EdgeInsets(top: 16, leading: 0, bottom: 24, trailing: 0))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .accessibilityLabel("Version \(appVersionLabel)")
    }

    // MARK: - Destinations

    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .playback:
            SettingsPlaybackView { path.append(Route.equalizer) }
                .settingsNavChrome()
        case .streaming:
            SettingsStreamingView {
                path.append(Route.downloads)
            }
            .settingsNavChrome()
        case .madeForYou:
            SettingsMadeForYouView()
                .settingsNavChrome()
        case .concerts:
            SettingsConcertsView()
                .settingsNavChrome()
        case .appearance:
            SettingsAppearanceView()
                .settingsNavChrome()
        case .siriShortcuts:
            SettingsSiriShortcutsView()
                .settingsNavChrome()
        case .librarySync:
            SettingsLibrarySyncView()
                .settingsNavChrome()
        case .listeningStats:
            YearWrappedView()
                .settingsNavChrome()
                .scrollIndicators(.hidden)
        case .appleWatch:
            SettingsWatchInfoView()
                .settingsNavChrome()
        case .connections:
            SettingsConnectionsView(path: $path)
                .settingsNavChrome()
        case .housemates:
            HousemateSettingsView()
                .settingsNavChrome()
        case .homeNetwork:
            SettingsHomeNetworkView()
                .settingsNavChrome()
        case .downloads:
            DownloadsView()
                .settingsNavChrome()
                .scrollIndicators(.hidden)
        case .diagnostics:
            DiagnosticsView()
                .settingsNavChrome()
                .scrollIndicators(.hidden)
        case .tvPairing:
            TVPairingView()
                .navigationTitle("Apple TV")
                .settingsNavChrome()
                .scrollIndicators(.hidden)
        case .connect:
            if let connect = session.connect {
                ConnectDevicePicker(connect: connect, embedded: true)
                    .settingsNavChrome()
                    .scrollIndicators(.hidden)
            } else {
                EmptyView()
            }
        case .equalizer:
            EqualizerSheet(detent: .constant(.large))
                .settingsNavChrome()
        }
    }

    // MARK: - Row helpers

    @ViewBuilder
    private func settingsValueRow(_ title: String, value: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                Text(value)
                    .foregroundStyle(DromeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack {
                Text(title)
                    .foregroundStyle(.white)
                Spacer()
                Text(value)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
    }

    private func settingsLink(
        title: String,
        systemImage: String,
        route: Route,
        subtitle: String? = nil,
        accessibilityId: String? = nil
    ) -> some View {
        Button {
            path.append(route)
        } label: {
            if dynamicTypeSize.isAccessibilitySize {
                // Icon beside the title leaves a column narrower than "Streaming"
                // or "Playback", so those words break mid-glyph. Stack the icon
                // above the title so each word gets the row width.
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Image(systemName: systemImage)
                            .font(.title3.weight(.semibold))
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .foregroundStyle(DromeTheme.accent)
                            .frame(minWidth: 28, minHeight: 28, alignment: .leading)
                        AccessibilityFittingLabel(text: title, font: .body)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                                .multilineTextAlignment(.leading)
                                .lineLimit(4)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.body.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(Color.white.opacity(0.28))
                }
                .padding(.vertical, subtitle == nil ? 2 : 4)
            } else {
                HStack(spacing: 14) {
                    Image(systemName: systemImage)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(DromeTheme.accent)
                        .frame(minWidth: 28, alignment: .center)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.body)
                            .foregroundStyle(.white)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                                .multilineTextAlignment(.leading)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.28))
                }
                .padding(.vertical, subtitle == nil ? 2 : 4)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier(accessibilityId ?? "drome.settings.link.\(title.lowercased())")
    }

    @ViewBuilder
    private func settingsIconLabel(title: String, systemImage: String?) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.title3.weight(.semibold))
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .foregroundStyle(DromeTheme.accent)
                    }
                    AccessibilityFittingLabel(text: title, font: .body)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.body.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .foregroundStyle(Color.white.opacity(0.28))
            }
        } else {
            HStack(spacing: 14) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(DromeTheme.accent)
                        .frame(minWidth: 28, alignment: .center)
                        .frame(width: 28)
                }
                Text(title)
                    .foregroundStyle(.white)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.28))
            }
        }
    }

    private func refreshListeningPreview() {
        let database = session.database
        let userKey = session.account.userKey
        Task.detached(priority: .utility) {
            let next = (try? database.listeningStats(userKey: userKey, period: .thisYear)) ?? .empty
            await MainActor.run { listeningPreview = next }
        }
    }
}

// MARK: - Shared chrome

extension View {
    /// Same solid inline bar on Settings root and every push — keeps List
    /// safe-area inset stable so content doesn’t start high then drop.
    func settingsNavChrome() -> some View {
        self
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .preferredColorScheme(.dark)
    }

    /// Shared List chrome for every Settings submenu — one section rhythm,
    /// one background, no per-page spacing drift.
    func settingsListPage() -> some View {
        self
            .listStyle(.insetGrouped)
            .listSectionSpacing(DromeTheme.Space.section)
            .scrollIndicators(.hidden)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            // The sheet may not inherit the tab stack's scroll margin.
            .dromeMiniPlayerClearance()
    }
}
