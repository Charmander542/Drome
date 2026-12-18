#if os(iOS) || os(macOS)
import CoreLocation
import Foundation

/// Approximate location for "near you" features (local radio stations,
/// concerts). Reduced accuracy only, and it never prompts on its own: call
/// `requestAccess()` from a tap that needs it. Weather keeps its own fetcher.
@MainActor
final class ApproxLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = ApproxLocation()

    struct Place: Codable, Equatable, Sendable {
        var latitude: Double
        var longitude: Double
        /// "Oakland"
        var city: String?
        /// State or province: "California", "CA".
        var region: String?
        /// ISO 3166-1 alpha-2: "US".
        var countryCode: String?

        /// "Oakland, CA" / "Oakland" / "US".
        var label: String {
            let parts = [city, region].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty { return parts.joined(separator: ", ") }
            return countryCode ?? "Near you"
        }
    }

    @Published private(set) var authorization: CLAuthorizationStatus
    @Published private(set) var lastPlace: Place?

    private let manager = CLLocationManager()
    private var accessWaiters: [CheckedContinuation<Void, Never>] = []
    private var locationWaiters: [CheckedContinuation<CLLocation?, Never>] = []
    /// Bumped when a request finishes, so a stale timeout can't end the next one.
    private var request = 0
    private var placeFetchedAt: Date?
    private static let storeKey = "approxLocation.lastPlace.v1"

    private override init() {
        authorization = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyReduced
        if let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let saved = try? JSONDecoder().decode(Place.self, from: data) {
            lastPlace = saved
        }
    }

    var isAllowed: Bool {
        #if os(macOS)
        // A Mac grants location as "always"; it has no while-in-use level.
        authorization == .authorizedAlways
        #else
        authorization == .authorizedWhenInUse || authorization == .authorizedAlways
        #endif
    }

    var isDenied: Bool {
        authorization == .denied || authorization == .restricted
    }

    /// The system prompt can still be shown.
    var canAsk: Bool { authorization == .notDetermined }

    /// Country to use when location is off: the last place, else the
    /// phone's region setting.
    var countryCode: String? {
        lastPlace?.countryCode ?? Locale.current.region?.identifier
    }

    /// Shows the system prompt if it hasn't been answered. True when allowed.
    func requestAccess() async -> Bool {
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                accessWaiters.append(continuation)
                if accessWaiters.count == 1 { manager.requestWhenInUseAuthorization() }
            }
        }
        return isAllowed
    }

    /// Where the listener is, with city and country names. Uses the saved
    /// place when it's under 30 minutes old (or when location is off).
    func place(refresh: Bool = false) async -> Place? {
        if !refresh, let lastPlace, let placeFetchedAt,
           -placeFetchedAt.timeIntervalSinceNow < 30 * 60 {
            return lastPlace
        }
        guard isAllowed, let location = await location() else { return lastPlace }
        var place = Place(
            latitude: (location.coordinate.latitude * 100).rounded() / 100,
            longitude: (location.coordinate.longitude * 100).rounded() / 100)
        if let mark = try? await CLGeocoder().reverseGeocodeLocation(location).first {
            place.city = mark.locality ?? mark.subAdministrativeArea
            place.region = mark.administrativeArea
            place.countryCode = mark.isoCountryCode
        } else {
            place.countryCode = lastPlace?.countryCode ?? Locale.current.region?.identifier
        }
        lastPlace = place
        placeFetchedAt = Date()
        if let data = try? JSONEncoder().encode(place) {
            UserDefaults.standard.set(data, forKey: Self.storeKey)
        }
        return place
    }

    private func location() async -> CLLocation? {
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
            self.authorization = status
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
