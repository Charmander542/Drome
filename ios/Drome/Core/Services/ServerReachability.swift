import Foundation

/// Probes home vs away URLs and picks the reachable base (Nautiline-style).
@MainActor
enum ServerReachability {
    enum Outcome: String {
        case home
        case away
        case unreachable
    }

    /// Prefer home when it answers quickly; otherwise the away `serverURL`.
    /// Re-run after network path changes — a Tailscale reconnect should flip
    /// `baseURL` without requiring a force-quit.
    @discardableResult
    static func probeAndSelect(client: SubsonicClient, account: Account) async -> Outcome {
        let previous = client.baseURL
        let outcome: Outcome
        if let home = account.homeURL {
            outcome = await probeHomeThenAway(client: client, account: account, home: home)
        } else {
            outcome = await probeSingleServer(client: client, account: account)
        }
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

    private static func probeSingleServer(
        client: SubsonicClient,
        account: Account
    ) async -> Outcome {
        client.setBaseURL(account.serverURL)
        do {
            try await client.ping(timeout: 5)
            DromeDiagnostics.logNetwork("reachability server OK \(account.serverURL.host ?? "")")
            return .away
        } catch {
            DromeDiagnostics.logNetwork("reachability server failed \(account.serverURL.host ?? "")")
            logUnreachableHint(account: account)
            return .unreachable
        }
    }

    private static func probeHomeThenAway(
        client: SubsonicClient,
        account: Account,
        home: URL
    ) async -> Outcome {
        // Prefer home when it answers quickly.
        client.setBaseURL(home)
        do {
            try await client.ping(timeout: 2.5)
            DromeDiagnostics.logNetwork("reachability home OK \(home.host ?? "")")
            return .home
        } catch {
            DromeDiagnostics.logNetwork("reachability home failed → away")
        }
        client.setBaseURL(account.serverURL)
        do {
            try await client.ping(timeout: 8)
            DromeDiagnostics.logNetwork("reachability away OK \(account.serverURL.host ?? "")")
            return .away
        } catch {
            DromeDiagnostics.logNetwork("reachability away also failed")
            logUnreachableHint(account: account)
            return .unreachable
        }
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
