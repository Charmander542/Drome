#if os(iOS) || os(macOS)
import Foundation

/// Stations saved on this phone, kept per server like Recently played.
/// Saving here works for every account; Navidrome's own station list only
/// takes new stations from admins.
@MainActor
final class RadioLibrary: ObservableObject {
    private static var libraries: [String: RadioLibrary] = [:]

    /// One library per server, shared by every Radio screen.
    static func forServer(_ serverKey: String) -> RadioLibrary {
        if let library = libraries[serverKey] { return library }
        let library = RadioLibrary(serverKey: serverKey)
        libraries[serverKey] = library
        return library
    }

    @Published private(set) var saved: [RadioStationInfo]
    private let defaultsKey: String

    private init(serverKey: String) {
        defaultsKey = "radio.saved.\(serverKey)"
        saved = UserDefaults.standard.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode([RadioStationInfo].self, from: $0) } ?? []
    }

    /// The server's stations and the phone's, one per stream, A to Z.
    func yours(server: [InternetRadioStation]) -> [RadioStationInfo] {
        RadioCatalog.yourStations(server: server.map(\.serverInfo), saved: saved)
    }

    /// Keeps a copy on this phone and returns it (the existing copy when
    /// it's already saved).
    @discardableResult
    func save(_ station: RadioStationInfo) -> RadioStationInfo {
        if let existing = RadioCatalog.Index(saved).entry(for: station) { return existing }
        var copy = station
        copy.id = RadioCatalog.phonePrefix + UUID().uuidString
        copy.source = .phone
        copy.addedAt = Date()
        saved.append(copy)
        persist()
        return copy
    }

    /// Removes the phone's copies of this station (same id, directory
    /// station or stream) and returns them, for Undo.
    @discardableResult
    func remove(matching station: RadioStationInfo) -> [RadioStationInfo] {
        let key = RadioCatalog.streamKey(station.streamUrl)
        let removed = saved.filter { copy in
            copy.id == station.id
                || RadioCatalog.streamKey(copy.streamUrl) == key
                || (station.directoryID != nil && copy.directoryID == station.directoryID)
        }
        guard !removed.isEmpty else { return [] }
        let ids = Set(removed.map(\.id))
        saved.removeAll { ids.contains($0.id) }
        persist()
        return removed
    }

    /// Puts back stations removed a moment ago.
    func restore(_ stations: [RadioStationInfo]) {
        let known = Set(saved.map(\.id))
        saved += stations.filter { !known.contains($0.id) }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

// MARK: - Conversions

extension DirectoryStation {
    /// The directory result as the Radio page shows it.
    var info: RadioStationInfo {
        let country = countrycode?.trimmingCharacters(in: .whitespaces).uppercased() ?? ""
        let region = state?.trimmingCharacters(in: .whitespaces) ?? ""
        return RadioStationInfo(
            id: RadioDirectory.previewIDPrefix + stationuuid,
            source: .directory,
            name: displayName,
            streamUrl: streamURLString,
            homePageUrl: homePageString,
            favicon: faviconString,
            tags: tagList,
            countryCode: country.isEmpty ? nil : country,
            state: region.isEmpty ? nil : region,
            languages: languageList,
            directoryID: stationuuid,
            clickCount: clickcount)
    }
}

extension InternetRadioStation {
    /// A Navidrome station as the Radio page shows it.
    var serverInfo: RadioStationInfo {
        RadioStationInfo(id: id, source: .server, name: name, streamUrl: streamUrl,
                         homePageUrl: RadioCatalog.webAddress(homePageUrl))
    }

    /// A station as it was played (Recently played); the id says where it
    /// came from.
    var playedInfo: RadioStationInfo {
        var info = serverInfo
        if id.hasPrefix(RadioCatalog.directoryPrefix) {
            info.source = .directory
            info.directoryID = String(id.dropFirst(RadioCatalog.directoryPrefix.count))
        } else if id.hasPrefix(RadioCatalog.phonePrefix) {
            info.source = .phone
        }
        return info
    }
}

extension RadioStationInfo {
    /// What RadioPlayer plays.
    var playable: InternetRadioStation {
        InternetRadioStation(id: id, name: name, streamUrl: streamUrl,
                             homePageUrl: RadioCatalog.webAddress(homePageUrl))
    }

    var homePageURL: URL? {
        RadioCatalog.webAddress(homePageUrl).flatMap(URL.init(string:))
    }
}

extension RadioPlayer {
    /// Whether this station is the one on air (or paused), by stream.
    func isCurrent(_ station: RadioStationInfo) -> Bool {
        guard let current else { return false }
        return current.id == station.id
            || RadioCatalog.streamKey(current.streamUrl) == RadioCatalog.streamKey(station.streamUrl)
    }
}
#endif
