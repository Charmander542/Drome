#if os(iOS) || os(macOS) || os(tvOS)
import CryptoKit
import Foundation

/// Keeps a listener's iPhone, iPad, Mac and Apple TV in step through iCloud's
/// key-value store. The apps share one bundle ID (drome.app), so they share
/// one store, tied to the Apple ID rather than the Navidrome account.
///
/// Three kinds of thing travel:
/// - Settings: an allowlist of UserDefaults keys (`CloudSettingsPolicy`),
///   last writer wins per key. Device-only values (account list, caches,
///   lyric lag for this Bluetooth route…) stay put.
/// - Taste steering: Tune Your Taste picks and recent early skips, per
///   Navidrome account (`CloudTaste`).
/// - Podcasts: subscriptions and episode positions (`CloudPodcasts`).
///
/// The store holds at most 1 MB and keys of at most 64 bytes, so each
/// setting sits under a short hash of its key with the real key inside.
/// Off in UI test walks, and when the listener turns it off in Settings.
@MainActor
final class CloudSync {
    static let shared = CloudSync()

    /// Local only: whether this device takes part. On by default.
    static let enabledKey = "boop.cloudSync.enabled"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    private let store = NSUbiquitousKeyValueStore.default
    private var started = false
    /// The last value of each synced setting this device sent or took, so a
    /// local change can be told apart from one just applied from iCloud.
    private var lastSynced: [String: NSObject] = [:]
    private var settingsCheck: Task<Void, Never>?
    private var tastePush: Task<Void, Never>?
    private var podcastPush: Task<Void, Never>?
    private weak var ratings: RatingsStore?
    private weak var podcasts: PodcastManager?

    private static let settingPrefix = "s."
    private static let tastePrefix = "taste."
    private static let podcastsKey = "podcasts.v1"
    /// Bigger values (long histories) aren't worth a slice of the 1 MB.
    private static let maxValueBytes = 64 * 1024

    private init() {}

    // MARK: - Start

    func start(podcasts: PodcastManager) {
        self.podcasts = podcasts
        guard !started, Self.isEnabled,
              !ProcessInfo.processInfo.arguments.contains("-UITestWalk") else { return }
        started = true
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store, queue: .main
        ) { [weak self] note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            MainActor.assumeIsolated { self?.remoteChanged(keys: keys) }
        }
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleSettingsCheck() }
        }
        store.synchronize()
        mergeSettingsAtStart()
        mergePodcasts()
        if let ratings { Task { await mergeTaste(ratings) } }
    }

    /// Turning sync off stops this device sending and taking changes; what's
    /// already in iCloud stays for the other devices.
    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on, let podcasts { start(podcasts: podcasts) }
    }

    private var active: Bool { started && Self.isEnabled }

    private func remoteChanged(keys: [String]) {
        guard active else { return }
        var settingsChanged = false
        var podcastsChanged = false
        var tasteChanged = false
        for key in keys {
            if key.hasPrefix(Self.settingPrefix) {
                if applyRemoteSetting(cloudKey: key) { settingsChanged = true }
            } else if key == Self.podcastsKey {
                podcastsChanged = true
            } else if key.hasPrefix(Self.tastePrefix) {
                tasteChanged = true
            }
        }
        if settingsChanged {
            NotificationCenter.default.post(name: .boopCloudSettingsChanged, object: nil)
        }
        if podcastsChanged { mergePodcasts() }
        if tasteChanged, let ratings { Task { await mergeTaste(ratings) } }
    }

    // MARK: - Settings

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func cloudKey(for localKey: String) -> String {
        settingPrefix + hash(localKey)
    }

    private func syncedDefaults() -> [String: NSObject] {
        var out: [String: NSObject] = [:]
        for (key, value) in UserDefaults.standard.dictionaryRepresentation()
        where CloudSettingsPolicy.syncs(key) {
            if let object = value as? NSObject { out[key] = object }
        }
        return out
    }

    private func mergeSettingsAtStart() {
        var applied = false
        for cloudKey in store.dictionaryRepresentation.keys where cloudKey.hasPrefix(Self.settingPrefix) {
            if applyRemoteSetting(cloudKey: cloudKey) { applied = true }
        }
        // What's here and not in iCloud yet goes up.
        let local = syncedDefaults()
        for (key, value) in local where store.object(forKey: Self.cloudKey(for: key)) == nil {
            push(key: key, value: value)
        }
        lastSynced = syncedDefaults()
        if applied {
            NotificationCenter.default.post(name: .boopCloudSettingsChanged, object: nil)
        }
    }

    /// Returns whether a local value changed.
    private func applyRemoteSetting(cloudKey: String) -> Bool {
        guard let entry = store.dictionary(forKey: cloudKey),
              let key = entry["k"] as? String, CloudSettingsPolicy.syncs(key) else { return false }
        let defaults = UserDefaults.standard
        if entry["gone"] as? Bool == true {
            guard defaults.object(forKey: key) != nil else { return false }
            lastSynced[key] = nil
            defaults.removeObject(forKey: key)
            return true
        }
        guard let value = entry["v"] as? NSObject else { return false }
        if let current = defaults.object(forKey: key) as? NSObject, current.isEqual(value) {
            lastSynced[key] = value
            return false
        }
        lastSynced[key] = value
        defaults.set(value, forKey: key)
        return true
    }

    private func push(key: String, value: NSObject) {
        if let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0),
           data.count > Self.maxValueBytes { return }
        store.set(["k": key, "v": value], forKey: Self.cloudKey(for: key))
        lastSynced[key] = value
    }

    private func scheduleSettingsCheck() {
        guard active, settingsCheck == nil else { return }
        settingsCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.settingsCheck = nil
            self?.pushChangedSettings()
        }
    }

    private func pushChangedSettings() {
        guard active else { return }
        let now = syncedDefaults()
        for (key, value) in now where !(lastSynced[key]?.isEqual(value) ?? false) {
            push(key: key, value: value)
        }
        for key in lastSynced.keys where now[key] == nil {
            // A tombstone, so a device that missed the change doesn't send it back.
            store.set(["k": key, "gone": true], forKey: Self.cloudKey(for: key))
            lastSynced[key] = nil
        }
    }

    // MARK: - Taste steering

    /// The account's ratings store, once its session is up.
    func bindTaste(_ ratings: RatingsStore) {
        self.ratings = ratings
        guard active else { return }
        Task { await mergeTaste(ratings) }
    }

    /// Tune Your Taste was saved, a skip was noted, or skips were cleared.
    func tasteChanged(_ ratings: RatingsStore) {
        guard active, ratings === self.ratings, tastePush == nil else { return }
        tastePush = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.tastePush = nil
            await self?.mergeTaste(ratings)
        }
    }

    private func mergeTaste(_ ratings: RatingsStore) async {
        let key = Self.tastePrefix + Self.hash(ratings.cloudUserKey)
        let remote = store.data(forKey: key).flatMap { try? JSONDecoder().decode(CloudTaste.self, from: $0) }
        let merged = await ratings.mergeCloudTaste(remote)
        guard merged != remote, remote != nil || merged != CloudTaste(),
              let data = try? JSONEncoder().encode(merged) else { return }
        store.set(data, forKey: key)
    }

    // MARK: - Podcasts

    func podcastsChanged() {
        // At most one pass every few seconds: positions save often while an
        // episode plays.
        guard active, podcastPush == nil else { return }
        podcastPush = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.podcastPush = nil
            self?.mergePodcasts()
        }
    }

    /// An unsubscribe here: remembered so other devices drop the show too.
    func podcastUnsubscribed(feedURL: String) {
        guard active else { return }
        var blob = remotePodcasts() ?? CloudPodcasts()
        blob.shows[feedURL] = nil
        blob.removed[feedURL] = Date().timeIntervalSince1970
        write(blob)
    }

    private func remotePodcasts() -> CloudPodcasts? {
        store.data(forKey: Self.podcastsKey).flatMap { try? JSONDecoder().decode(CloudPodcasts.self, from: $0) }
    }

    private func write(_ blob: CloudPodcasts) {
        guard let data = try? JSONEncoder().encode(blob) else { return }
        store.set(data, forKey: Self.podcastsKey)
    }

    private func mergePodcasts() {
        guard active, let podcasts else { return }
        let remote = remotePodcasts()
        let merged = podcasts.mergeCloud(remote)
        if merged != remote { write(merged) }
    }
}

extension Notification.Name {
    /// Synced settings arrived from another device; caches that read
    /// UserDefaults once (accent colour, EQ…) can reload.
    static let boopCloudSettingsChanged = Notification.Name("boop.cloudSettingsChanged")
}
#endif
