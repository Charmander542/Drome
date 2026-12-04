import Foundation

/// Probes home vs away URLs and picks the reachable base (Nautiline-style).
@MainActor
enum ServerReachability {
    enum Outcome: String {
        case home
        case away
        case unreachable
        /// A newer probe superseded this one; nothing was changed.
        case cancelled
    }

    /// Prefer home when it answers quickly; otherwise the away `serverURL`.
    /// Re-run after network path changes — a Tailscale reconnect should flip
    /// `baseURL` without requiring a force-quit.
    ///
    /// Candidates are pinged at their own URL and `baseURL` changes only once,
    /// to a server that answered. A cancelled probe, or one where nothing
    /// answered, leaves `baseURL` alone. (A cancelled probe used to fall
    /// through both pings instantly and switch home → away on 2026-12-03,
    /// rebuilding the playing track against a host that wasn't up.)
    @discardableResult
    static func probeAndSelect(client: SubsonicClient, account: Account) async -> Outcome {
        let previous = client.baseURL
        let outcome = await probe(client: client, account: account)
        if client.baseURL != previous {
            NotificationCenter.default.post(
                name: .dromeServerBaseURLChanged,
                object: nil,
                userInfo: [
                    "from": previous.absoluteString,
                    "to": client.baseURL.absoluteString,
                    "outcome": outcome.rawValue
                ])
            DromeDiagnostics.logNetwork(
                "reachability base \(previous.host ?? "?") → \(client.baseURL.host ?? "?") (\(outcome.rawValue))")
        }
        return outcome
    }

    private struct Candidate {
        let url: URL
        let outcome: Outcome
        let timeout: TimeInterval
        let label: String
    }

    private static func candidates(for account: Account) -> [Candidate] {
        guard let home = account.homeURL else {
            return [Candidate(url: account.serverURL, outcome: .away, timeout: 5, label: "server")]
        }
        return [
            Candidate(url: home, outcome: .home, timeout: 2.5, label: "home"),
            Candidate(url: account.serverURL, outcome: .away, timeout: 8, label: "away"),
        ]
    }

    private static func probe(client: SubsonicClient, account: Account) async -> Outcome {
        let list = candidates(for: account)
        for (index, candidate) in list.enumerated() {
            do {
                try await client.ping(timeout: candidate.timeout, at: candidate.url)
            } catch {
                if Task.isCancelled || isCancellation(error) {
                    DromeDiagnostics.logNetwork("reachability probe cancelled — keeping \(client.baseURL.host ?? "?")")
                    return .cancelled
                }
                let next = index + 1 < list.count ? " → \(list[index + 1].label)" : ""
                DromeDiagnostics.logNetwork(
                    "reachability \(candidate.label) failed\(next) (\(failureSummary(error)))")
                continue
            }
            if Task.isCancelled {
                DromeDiagnostics.logNetwork("reachability probe cancelled — keeping \(client.baseURL.host ?? "?")")
                return .cancelled
            }
            DromeDiagnostics.logNetwork("reachability \(candidate.label) OK \(candidate.url.host ?? "")")
            client.setBaseURL(candidate.url)
            return candidate.outcome
        }
        // Keep the current base, except: it isn't a candidate any more (Home
        // network just removed in Settings), or it's the home URL while off
        // Wi-Fi (the client starts on home at launch, and the Wi-Fi-only
        // home retry would never move it). Then use the server URL.
        let stale = !list.contains(where: { $0.url == client.baseURL })
        let homeOffWiFi = client.baseURL == account.homeURL && !ConnectivityMonitor.lastHasWiFi
        if stale || homeOffWiFi {
            client.setBaseURL(account.serverURL)
        }
        DromeDiagnostics.logNetwork(
            "reachability: nothing answered — keeping \(client.baseURL.host ?? "?")")
        logUnreachableHint(account: account)
        return .unreachable
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        return (error as? URLError)?.code == .cancelled
    }

    private static func failureSummary(_ error: Error) -> String {
        if let url = error as? URLError { return "URLError \(url.code.rawValue)" }
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code)"
    }

    /// Downloads keyed under a `192.168.*` host mean the primary Server URL is
    /// LAN-only — off-home streaming cannot work until Server is a reachable
    /// away URL (Tailscale / Cloudflare) and LAN sits under Home network.
    private static func logUnreachableHint(account: Account) {
        let serverHost = account.serverURL.host
        let homeHost = account.homeURL?.host
        if PlaybackPreferences.isLocalNetworkHost(serverHost) {
            DromeDiagnostics.logNetwork(
                "reachability hint: Server host \(serverHost ?? "?") is LAN-only — "
                + "set Server to Tailscale/Cloudflare and put the LAN URL under Home network")
            return
        }
        if let homeHost, homeHost == serverHost {
            DromeDiagnostics.logNetwork(
                "reachability hint: home and away are the same host (\(homeHost))")
        }
    }
}
