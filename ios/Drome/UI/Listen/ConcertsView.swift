// The tvOS app compiles this folder too and has no Concerts page.
#if os(iOS) || os(macOS)
import CoreLocation
import EventKit
#if os(iOS)
import EventKitUI
import SafariServices
#endif
import SwiftUI

/// Listen ▸ Concerts: upcoming shows for the listener's favorite artists,
/// near them or anywhere, a month at a time. Tickets open in Safari inside
/// the app; Add to Calendar uses the system's event editor.
struct ConcertsView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    @Environment(\.openURL) private var openURL
    @Environment(\.tabPopToRootTrigger) private var tabPopToRootTrigger
    @Environment(\.tabScrollToTopTrigger) private var tabScrollToTopTrigger
    @StateObject private var finder = ConcertFinder.shared
    @ObservedObject private var location = ApproxLocation.shared
    @AppStorage("concerts.setupCardHidden") private var setupCardHidden = false
    @State private var browsing: ConcertLink?
    @State private var calendarShow: ConcertListing.Show?
    @State private var askingForLocation = false
    @State private var scrollToTopToken = 0

    private static let topID = "concerts-top"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.topID)
                    header
                    if showsSetupCard {
                        setupCard
                    }
                    content
                    footer
                }
                .padding(.bottom, DromeTheme.Space.xl)
            }
            .refreshable {
                await finder.refresh(session)
            }
            .onChange(of: scrollToTopToken) { _, _ in
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo(Self.topID, anchor: .top)
                }
            }
        }
        .navigationTitle("Concerts")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await finder.load(session)
        }
        .onChange(of: location.isAllowed) { _, _ in
            Task { await finder.locationChanged(session) }
        }
        .onChange(of: tabPopToRootTrigger) { _, trigger in
            if trigger > 0 { scrollToTopToken += 1 }
        }
        .onChange(of: tabScrollToTopTrigger) { _, trigger in
            if trigger > 0 { scrollToTopToken += 1 }
        }
        .sheet(item: $browsing) { link in
            ConcertSafariView(url: link.url)
                .ignoresSafeArea()
        }
        .sheet(item: $calendarShow) { show in
            ConcertCalendarSheet(show: show) { calendarShow = nil }
                .ignoresSafeArea()
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Your artists on tour")
                    // A size above the month headings below it.
                    .font(.title.weight(.bold))
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
            // Side by side when they fit; stacked with large text.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { scopeControls }
                VStack(alignment: .leading, spacing: 8) { scopeControls }
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.lg)
    }

    private var subtitle: String {
        if let progress = finder.progress, progress.total > 0 {
            if progress.checked == 0 {
                return progress.total == 1 ? "Checking one artist…" : "Checking \(progress.total) artists…"
            }
            return "Checked \(progress.checked) of \(progress.total) artists…"
        }
        let count = finder.artists.count
        if count == 0 {
            return finder.isLoading ? "Finding your favorite artists…" : "Shows from the artists you play most"
        }
        return count == 1
            ? "Upcoming shows from your favorite artist"
            : "Upcoming shows from your \(count) favorite artists"
    }

    /// "Near Oakland, CA" and "Anywhere" make the toggle once location is
    /// allowed. Until then the list is from anywhere, and the other half
    /// asks for location: never on its own, only from this tap.
    @ViewBuilder
    private var scopeControls: some View {
        if location.isAllowed {
            scopePill(nearLabel, symbol: "location.fill", selected: finder.scope == .nearMe) {
                Task { await finder.setScope(.nearMe, session: session) }
            }
            scopePill("Anywhere", symbol: "globe", selected: finder.scope == .anywhere) {
                Task { await finder.setScope(.anywhere, session: session) }
            }
        } else {
            scopePill("Anywhere", symbol: "globe", selected: true) {}
                .allowsHitTesting(false)
            nearMeButton
        }
    }

    private var nearLabel: String {
        guard let place = finder.searchedNear ?? location.lastPlace else { return "Near me" }
        return "Near \(place.label)"
    }

    private func scopePill(
        _ title: String, symbol: String, selected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                Text(title)
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(height: 36)
            .foregroundStyle(selected ? DromeTheme.contrastingInk(on: accent) : Color.white)
            .background(Capsule().fill(selected ? accent : Color.white.opacity(0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var nearMeButton: some View {
        Button {
            guard !location.isDenied else {
                // Turned down before: only Settings can change it now.
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                return
            }
            Task {
                askingForLocation = true
                _ = await finder.useLocation(session)
                askingForLocation = false
            }
        } label: {
            HStack(spacing: 6) {
                if askingForLocation {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else {
                    Image(systemName: "location.fill")
                }
                Text(location.isDenied ? "Turn on location" : "Show concerts near me")
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(Capsule().fill(Color.white.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(askingForLocation)
        .accessibilityHint(location.isDenied
            ? "Opens Settings to let Boop use your approximate location"
            : "Uses your approximate location")
    }

    // MARK: Setup card

    /// MusicBrainz is the fallback: say what a Ticketmaster key adds. Not
    /// when there's a key and Ticketmaster just couldn't be reached.
    private var showsSetupCard: Bool {
        guard finder.source == .musicBrainz else { return false }
        if finder.keyRejected { return true }
        return !finder.hasDeviceKey && finder.companionHasKey != true && !setupCardHidden
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: finder.keyRejected ? "exclamationmark.triangle.fill" : "ticket.fill")
                    .font(.title3)
                    .foregroundStyle(accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(finder.keyRejected ? "Ticketmaster didn't take your key" : "See every show near you")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(setupText)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if !finder.keyRejected {
                    Button {
                        withAnimation { setupCardHidden = true }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(DromeTheme.muted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide")
                }
            }
            NavigationLink {
                SettingsConcertsView()
                    .settingsNavChrome()
            } label: {
                Text(finder.keyRejected ? "Check your key" : "Add a Ticketmaster key")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .background(Capsule().fill(accent))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.leading, 40)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
            .fill(DromeTheme.elevated))
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.lg)
    }

    private var setupText: String {
        if finder.keyRejected {
            return "Showing festivals and tours from MusicBrainz for now. Check the key in Settings."
        }
        var text = "These are festivals and tours from MusicBrainz. A free Ticketmaster key in Settings finds every show near you."
        if session.account.wishlistURL != nil {
            text += " Or set DROME_TICKETMASTER_API_KEY on your companion server, for everyone on it."
        }
        return text
    }

    // MARK: List

    @ViewBuilder
    private var content: some View {
        if !finder.months.isEmpty {
            ForEach(finder.months) { month in
                HomeSectionHeader(title: month.title, showsChevron: false)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, DromeTheme.Space.xl)
                    .padding(.bottom, DromeTheme.Space.md)
                ForEach(month.shows) { show in
                    ConcertCard(
                        show: show,
                        artist: finder.artist(named: show.concert.artist),
                        accent: accent,
                        homeCountry: location.countryCode,
                        openLink: { openPage($0) },
                        addToCalendar: { calendarShow = show })
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.bottom, DromeTheme.Space.md)
                }
            }
            if finder.elsewhere > 0, finder.searchedNear != nil {
                furtherAway
            }
        } else if finder.isLoading || !finder.hasLoaded {
            loadingCards
        } else if finder.artists.isEmpty {
            if finder.couldNotCheck {
                emptyState(
                    symbol: "wifi.exclamationmark",
                    title: "Couldn't reach your server",
                    text: "Concerts follow the artists you play most. Pull down to try again.")
            } else {
                emptyState(
                    symbol: "music.mic",
                    title: "No favorites yet",
                    text: "Concerts follow the artists you play most. Play a few albums and their shows land here.")
            }
        } else if finder.couldNotCheck {
            emptyState(
                symbol: "wifi.exclamationmark",
                title: "Couldn't check for shows",
                text: "Pull down to try again.")
        } else if let place = finder.searchedNear {
            emptyState(
                symbol: "location",
                title: "Nothing near you yet",
                text: finder.elsewhere > 0
                    ? "Your artists have \(finder.elsewhere == 1 ? "a show" : "\(finder.elsewhere) shows") further away."
                    : "None of your favorite artists have shows within \(ConcertFinder.radiusMiles) miles of \(place.label).",
                actionTitle: "Look anywhere"
            ) {
                await finder.setScope(.anywhere, session: session)
            }
        } else {
            emptyState(
                symbol: "calendar",
                title: "No shows announced",
                text: "None of your favorite artists have dates coming up. New tours land here as they're announced.")
        }
    }

    private var furtherAway: some View {
        HStack(spacing: 12) {
            Image(systemName: "globe")
                .foregroundStyle(accent)
            Text(finder.elsewhere == 1 ? "1 more show further away" : "\(finder.elsewhere) more shows further away")
                .font(.subheadline)
                .foregroundStyle(.white)
            Spacer(minLength: 8)
            Button("Show") {
                Task { await finder.setScope(.anywhere, session: session) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(accent)
            .buttonStyle(.plain)
            .accessibilityLabel("Show concerts anywhere")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
            .fill(DromeTheme.elevated))
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.sm)
    }

    /// Card-shaped blanks while the first answers come in.
    private var loadingCards: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(alignment: .top, spacing: 14) {
                    RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                        .fill(DromeTheme.elevated2)
                        .frame(width: 54, height: 66)
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().fill(Color.white.opacity(0.08)).frame(width: 150, height: 14)
                        Capsule().fill(Color.white.opacity(0.06)).frame(width: 190, height: 12)
                        Capsule().fill(Color.white.opacity(0.06)).frame(width: 90, height: 12)
                    }
                    .padding(.top, 6)
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(height: 140, alignment: .top)
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
                    .fill(DromeTheme.elevated))
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.xl)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Looking for concerts")
    }

    private func emptyState(
        symbol: String, title: String, text: String,
        actionTitle: String? = nil, action: (() async -> Void)? = nil
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(accent)
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button {
                    Task { await action() }
                } label: {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 48)
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        let lines = footerLines
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lines, id: \.self) { line in
                    Text(line)
                }
            }
            .font(.footnote)
            .foregroundStyle(DromeTheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, DromeTheme.Space.xl)
        }
    }

    private var footerLines: [String] {
        var lines: [String] = []
        if let problem = finder.problem, !finder.couldNotCheck {
            lines.append(problem)
        }
        if let source = finder.source, !finder.artists.isEmpty {
            var line: String
            switch source {
            case .companion: line = "From Ticketmaster, through your companion server"
            case .ticketmaster: line = "From Ticketmaster"
            case .musicBrainz: line = "Festivals and tours from MusicBrainz"
            }
            if let updated = finder.updatedAt, !finder.isLoading {
                line += " · updated \(Self.relative(updated))"
            }
            lines.append(line)
        }
        return lines
    }

    private static func relative(_ date: Date) -> String {
        guard Date().timeIntervalSince(date) >= 60 else { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func openPage(_ url: URL) {
        // Safari inside the app for web pages; anything else goes to its app.
        if let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            browsing = ConcertLink(url: url)
        } else {
            openURL(url)
        }
    }
}

// MARK: - Card

private struct ConcertCard: View {
    let show: ConcertListing.Show
    let artist: FavoriteArtist
    let accent: Color
    /// The listener's country: a show abroad names its country.
    let homeCountry: String?
    let openLink: (URL) -> Void
    let addToCalendar: () -> Void

    private static let photoSize: CGFloat = 52

    private var concert: Concert { show.concert }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    ConcertDateBlock(day: concert.day, accent: accent)
                    details
                }
                .accessibilityElement(children: .combine)
                photo
            }
            // Side by side when they fit; stacked with large text.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    primaryButton
                    calendarButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    primaryButton
                    calendarButton
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
            .fill(DromeTheme.elevated))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(show.artistLine)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(2)
            if concert.hasOwnTitle {
                Text(concert.title)
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.8))
                    .lineLimit(2)
            }
            if !placeLine.isEmpty {
                Text(placeLine)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(2)
            }
            if let when = whenLine {
                Text(when)
                    .font(.footnote)
                    .foregroundStyle(DromeTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "The Fillmore · San Francisco, CA", plus the country for a show abroad.
    private var placeLine: String {
        var line = concert.placeLine
        if let code = concert.countryCode?.uppercased(), !code.isEmpty,
           code != homeCountry?.uppercased(),
           let country = Locale.current.localizedString(forRegionCode: code) {
            line += line.isEmpty ? country : ", \(country)"
        }
        return line
    }

    /// "7:30 PM", or "Festival · Jun 18 – 20".
    private var whenLine: String? {
        var parts: [String] = []
        if concert.isFestival { parts.append("Festival") }
        if let span = ConcertDates.spanLabel(day: concert.day, endDay: concert.endDay) {
            parts.append(span)
        } else if let time = ConcertDates.timeLabel(concert.time) {
            parts.append(time)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var photo: some View {
        if artist.id.isEmpty {
            FavoriteArtistPhoto(artist: artist, size: Self.photoSize)
                .accessibilityHidden(true)
        } else {
            NavigationLink {
                ArtistDetailView(artistID: artist.id, placeholderName: artist.name)
            } label: {
                FavoriteArtistPhoto(artist: artist, size: Self.photoSize)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(artist.name)
            .accessibilityHint("Opens the artist")
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        if let url = concert.ticketsURL.flatMap(URL.init(string:)) {
            Button {
                openLink(url)
            } label: {
                pill("Tickets", symbol: "ticket.fill", primary: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the ticket page")
        } else if let url = concert.infoURL.flatMap(URL.init(string:)) {
            // MusicBrainz sells nothing: its page has the line-up and links.
            Button {
                openLink(url)
            } label: {
                pill("Details", symbol: "info.circle", primary: false)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the event on MusicBrainz")
        }
    }

    private var calendarButton: some View {
        Button(action: addToCalendar) {
            pill("Add to Calendar", symbol: "calendar.badge.plus", primary: false)
        }
        .buttonStyle(.plain)
    }

    private func pill(_ title: String, symbol: String, primary: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(title)
                .lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(primary ? DromeTheme.contrastingInk(on: accent) : Color.white)
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(Capsule().fill(primary ? accent : Color.white.opacity(0.12)))
        .contentShape(Capsule())
    }
}

/// "SAT / 14 / MAR", read aloud as the full date.
private struct ConcertDateBlock: View {
    let day: String
    let accent: Color

    var body: some View {
        let block = ConcertDates.block(day)
        VStack(spacing: 0) {
            Text(block?.weekday ?? "")
                .font(DromeTheme.overlineFont)
                .foregroundStyle(DromeTheme.muted)
            Text(block?.day ?? "–")
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
            Text(block?.month ?? "")
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)
        }
        .frame(width: 54)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
            .fill(DromeTheme.elevated2))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(day))
    }

    private static func spoken(_ day: String) -> String {
        guard let date = ConcertDates.date(day) else { return day }
        let formatter = DateFormatter()
        // `date` is noon UTC on the show's day.
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateStyle = .full
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}

// MARK: - Tickets and calendar

private struct ConcertLink: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

#if os(macOS)
/// Tickets open in the Mac's browser; the sheet closes itself.
private struct ConcertSafariView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .onAppear {
                NSWorkspace.shared.open(url)
                dismiss()
            }
    }
}
#else
private struct ConcertSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let safari = SFSafariViewController(url: url)
        safari.dismissButtonStyle = .close
        return safari
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif

/// The system's new-event editor, filled in. Since iOS 17 it runs outside
/// the app, so adding a show needs no calendar permission and Boop never
/// sees the listener's calendars.
#if os(macOS)
/// The Mac has no in-app event editor: the show goes to Calendar as an
/// .ics file, which asks before adding it. No calendar permission needed.
private struct ConcertCalendarSheet: View {
    let show: ConcertListing.Show
    let onDone: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .onAppear {
                if let file = Self.calendarFile(for: show) {
                    NSWorkspace.shared.open(file)
                }
                onDone()
            }
    }

    private static func calendarFile(for show: ConcertListing.Show) -> URL? {
        let concert = show.concert
        let title: String
        if concert.isFestival {
            title = concert.hasOwnTitle ? "\(concert.title): \(show.artistLine)" : show.artistLine
        } else if let venue = concert.venue, !venue.isEmpty {
            title = "\(show.artistLine) at \(venue)"
        } else {
            title = show.artistLine
        }
        guard let span = ConcertDates.calendarSpan(concert) else { return nil }
        let address = [concert.venue, concert.city, concert.region]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")

        var lines = [
            "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Boop//Concerts//EN",
            "BEGIN:VEVENT",
            "UID:\(UUID().uuidString)@boop",
            "DTSTAMP:\(stamp(Date()))",
        ]
        if span.isAllDay {
            let days = DateFormatter()
            days.calendar = Calendar(identifier: .gregorian)
            days.locale = Locale(identifier: "en_US_POSIX")
            days.dateFormat = "yyyyMMdd"
            let lastDay = Calendar.current.date(byAdding: .day, value: 1, to: span.end) ?? span.end
            lines.append("DTSTART;VALUE=DATE:\(days.string(from: span.start))")
            lines.append("DTEND;VALUE=DATE:\(days.string(from: lastDay))")
        } else {
            lines.append("DTSTART:\(stamp(span.start))")
            lines.append("DTEND:\(stamp(span.end))")
        }
        lines.append("SUMMARY:\(escaped(title))")
        if !address.isEmpty { lines.append("LOCATION:\(escaped(address))") }
        if let link = concert.ticketsURL ?? concert.infoURL { lines.append("URL:\(link)") }
        if concert.hasOwnTitle && !concert.isFestival { lines.append("DESCRIPTION:\(escaped(concert.title))") }
        lines += ["END:VEVENT", "END:VCALENDAR"]

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("Boop-\(UUID().uuidString.prefix(8)).ics")
        do {
            try lines.joined(separator: "\r\n").write(to: file, atomically: true, encoding: .utf8)
            return file
        } catch {
            return nil
        }
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
#else
private struct ConcertCalendarSheet: UIViewControllerRepresentable {
    let show: ConcertListing.Show
    let onDone: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDone: onDone)
    }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let store = EKEventStore()
        let editor = EKEventEditViewController()
        editor.eventStore = store
        editor.event = Self.event(for: show, in: store)
        editor.editViewDelegate = context.coordinator
        return editor
    }

    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {}

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let onDone: () -> Void

        init(onDone: @escaping () -> Void) {
            self.onDone = onDone
        }

        func eventEditViewController(
            _ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction
        ) {
            onDone()
        }
    }

    private static func event(for show: ConcertListing.Show, in store: EKEventStore) -> EKEvent {
        let concert = show.concert
        let event = EKEvent(eventStore: store)
        if concert.isFestival {
            event.title = concert.hasOwnTitle ? "\(concert.title): \(show.artistLine)" : show.artistLine
        } else if let venue = concert.venue, !venue.isEmpty {
            event.title = "\(show.artistLine) at \(venue)"
        } else {
            event.title = show.artistLine
        }
        if let span = ConcertDates.calendarSpan(concert) {
            event.startDate = span.start
            event.endDate = span.end
            event.isAllDay = span.isAllDay
            // The venue's clock for a timed show; all-day entries float.
            event.timeZone = span.timeZone
        }
        let address = [concert.venue, concert.city, concert.region]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        if !address.isEmpty {
            let place = EKStructuredLocation(title: address)
            if let latitude = concert.latitude, let longitude = concert.longitude {
                place.geoLocation = CLLocation(latitude: latitude, longitude: longitude)
            }
            event.structuredLocation = place
        }
        if let link = concert.ticketsURL ?? concert.infoURL {
            event.url = URL(string: link)
        }
        if concert.hasOwnTitle && !concert.isFestival {
            event.notes = concert.title
        }
        return event
    }
}
#endif
#endif
