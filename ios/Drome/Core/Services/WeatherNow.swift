import Foundation
import SwiftUI
#if os(iOS)
import CoreLocation
import WeatherKit
#endif

/// The weather where the listener is, for Made for you's weather card.
///
/// Approximate location only, asked for once — when weather mixes are turned
/// on in Settings, never from Home — and Apple Weather's current conditions,
/// kept for an hour. iPhone only; elsewhere there's no weather card.
@MainActor
enum WeatherNow {
    private static let readingKey = "drome.mfy.weather.reading"
    private static let placeKey = "drome.mfy.weather.place"
    /// A reading this fresh is reused rather than asked for again.
    private static let freshFor: TimeInterval = 60 * 60
    /// When Apple Weather can't be reached, a reading this old still stands.
    private static let staleFor: TimeInterval = 3 * 60 * 60

    #if os(iOS)
    private static var inFlight: Task<WeatherReading?, Never>?
    #endif

    /// The weather card for right now, or nil (weather mixes off, location
    /// not allowed, or Apple Weather unreachable).
    static func currentMoment() async -> MixMoment? {
        guard MadeForYouPreferences.weatherEnabled, let reading = await reading() else { return nil }
        return MixMoments.weather(reading)
    }

    /// Latitude of the last place weather was read for, so seasons flip south
    /// of the equator. Rounded; nil until weather mixes have run once.
    static var lastLatitude: Double? {
        guard MadeForYouPreferences.weatherEnabled else { return nil }
        return storedPlace?.latitude
    }

    static func reading() async -> WeatherReading? {
        #if DEBUG
        if let forced = debugReading() { return forced }
        #endif
        if let cached = cachedReading, -cached.at.timeIntervalSinceNow < freshFor { return cached }
        #if os(iOS)
        if let inFlight { return await inFlight.value }
        let task = Task { await fetch() }
        inFlight = task
        let fresh = await task.value
        inFlight = nil
        if let fresh { return fresh }
        if let cached = cachedReading, -cached.at.timeIntervalSinceNow < staleFor { return cached }
        return nil
        #else
        return nil
        #endif
    }

    /// Settings: ask for approximate location (the system prompt, the first
    /// time). True when Boop may use it.
    static func requestAccess() async -> Bool {
        #if os(iOS)
        return await LocationFetcher.shared.requestAccess()
        #else
        return false
        #endif
    }

    /// Location was turned down (or restricted) for Boop.
    static var accessDenied: Bool {
        #if os(iOS)
        return LocationFetcher.shared.isDenied
        #else
        return true
        #endif
    }

    /// Weather mixes turned off: drop the cached reading and place.
    static func forget() {
        UserDefaults.standard.removeObject(forKey: readingKey)
        UserDefaults.standard.removeObject(forKey: placeKey)
    }

    // MARK: - Private

    private struct Place: Codable {
        var latitude: Double
        var longitude: Double
        var at: Date
    }

    private static var cachedReading: WeatherReading? {
        guard let data = UserDefaults.standard.data(forKey: readingKey) else { return nil }
        return try? JSONDecoder().decode(WeatherReading.self, from: data)
    }

    private static var storedPlace: Place? {
        guard let data = UserDefaults.standard.data(forKey: placeKey) else { return nil }
        return try? JSONDecoder().decode(Place.self, from: data)
    }

    #if os(iOS)
    private static func fetch() async -> WeatherReading? {
        var location = await LocationFetcher.shared.location()
        if let location {
            // Kept to about a kilometre: plenty for weather.
            let place = Place(
                latitude: (location.coordinate.latitude * 100).rounded() / 100,
                longitude: (location.coordinate.longitude * 100).rounded() / 100,
                at: Date())
            if let data = try? JSONEncoder().encode(place) {
                UserDefaults.standard.set(data, forKey: placeKey)
            }
        } else if LocationFetcher.shared.isAllowed, let place = storedPlace,
                  -place.at.timeIntervalSinceNow < 24 * 60 * 60 {
            // No fix right now (indoors, airplane mode): where they were today.
            location = CLLocation(latitude: place.latitude, longitude: place.longitude)
        }
        guard let location else { return nil }
        do {
            let current = try await WeatherService.shared.weather(for: location, including: .current)
            let reading = WeatherReading(
                sky: sky(current.condition),
                celsius: current.temperature.converted(to: .celsius).value,
                isDaylight: current.isDaylight,
                at: Date())
            if let data = try? JSONEncoder().encode(reading) {
                UserDefaults.standard.set(data, forKey: readingKey)
            }
            return reading
        } catch {
            return nil
        }
    }

    private static func sky(_ condition: WeatherCondition) -> WeatherReading.Sky {
        switch condition {
        case .isolatedThunderstorms, .scatteredThunderstorms, .thunderstorms, .strongStorms,
             .tropicalStorm, .hurricane, .hail:
            return .storm
        case .blizzard, .blowingSnow, .flurries, .heavySnow, .snow, .sunFlurries, .sleet,
             .wintryMix, .freezingRain, .freezingDrizzle:
            return .snow
        case .drizzle, .rain, .heavyRain, .sunShowers:
            return .rain
        case .foggy, .haze, .smoky, .blowingDust:
            return .fog
        case .breezy, .windy:
            return .wind
        case .hot:
            return .hot
        case .frigid:
            return .frigid
        case .clear, .mostlyClear:
            return .clear
        case .partlyCloudy:
            return .partlyCloudy
        case .cloudy, .mostlyCloudy:
            return .cloudy
        @unknown default:
            return .cloudy
        }
    }
    #endif

    #if DEBUG
    /// Launch with `-drome.debug.weather rain,12,day` (sky, °C, day|night) to
    /// see a weather card without location or Apple Weather.
    private static func debugReading() -> WeatherReading? {
        guard let raw = UserDefaults.standard.string(forKey: "drome.debug.weather") else { return nil }
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first, let sky = WeatherReading.Sky(rawValue: first) else { return nil }
        let celsius = parts.count > 1 ? Double(parts[1]) ?? 15 : 15
        let daylight = parts.count > 2 ? parts[2] != "night" : true
        return WeatherReading(sky: sky, celsius: celsius, isDaylight: daylight, at: Date())
    }
    #endif
}

#if os(iOS)
/// One-shot approximate location. Never asks for permission unless told to.
@MainActor
private final class LocationFetcher: NSObject, CLLocationManagerDelegate {
    static let shared = LocationFetcher()

    private let manager = CLLocationManager()
    private var accessWaiters: [CheckedContinuation<Void, Never>] = []
    private var locationWaiters: [CheckedContinuation<CLLocation?, Never>] = []
    /// Bumped when a location request finishes, so a stale timeout can't end the next one.
    private var request = 0

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyReduced
    }

    var isAllowed: Bool {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: return true
        default: return false
        }
    }

    var isDenied: Bool {
        switch manager.authorizationStatus {
        case .denied, .restricted: return true
        default: return false
        }
    }

    func requestAccess() async -> Bool {
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                accessWaiters.append(continuation)
                if accessWaiters.count == 1 { manager.requestWhenInUseAuthorization() }
            }
        }
        return isAllowed
    }

    func location() async -> CLLocation? {
        guard isAllowed else { return nil }
        if let recent = manager.location, -recent.timestamp.timeIntervalSinceNow < 15 * 60 {
            return recent
        }
        return await withCheckedContinuation { continuation in
            locationWaiters.append(continuation)
            guard locationWaiters.count == 1 else { return }
            let started = request
            manager.requestLocation()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.request == started else { return }
                self.finish(nil)
            }
        }
    }

    private func finish(_ location: CLLocation?) {
        request += 1
        let waiters = locationWaiters
        locationWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: location) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            // Called once on setup too, before anyone has answered.
            guard status != .notDetermined else { return }
            let waiters = self.accessWaiters
            self.accessWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let latest = locations.last
        Task { @MainActor in self.finish(latest) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }
}
#endif

/// The Apple Weather mark and its legal link — shown wherever a weather card
/// or the weather setting appears, as WeatherKit requires. Until (or unless)
/// WeatherKit hands over its mark, the name and Apple's standard legal page
/// stand in, so the credit never goes missing.
struct WeatherAttributionView: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var mark: (light: URL, dark: URL)?
    @State private var legal: URL?

    private static let standardLegalPage = URL(string: "https://weatherkit.apple.com/legal-attribution.html")!

    var body: some View {
        #if os(iOS)
        HStack(spacing: 10) {
            Group {
                if let mark {
                    AsyncImage(url: colorScheme == .dark ? mark.dark : mark.light) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        name
                    }
                    .frame(height: 12)
                } else {
                    name
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Apple Weather")
            Link("Other data sources", destination: legal ?? Self.standardLegalPage)
                .font(.caption2)
                .foregroundStyle(DromeTheme.muted)
        }
        .task {
            guard mark == nil,
                  let attribution = try? await WeatherService.shared.attribution else { return }
            mark = (attribution.combinedMarkLightURL, attribution.combinedMarkDarkURL)
            legal = attribution.legalPageURL
        }
        #else
        EmptyView()
        #endif
    }

    private var name: some View {
        Text("Apple Weather")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(DromeTheme.muted)
    }
}
