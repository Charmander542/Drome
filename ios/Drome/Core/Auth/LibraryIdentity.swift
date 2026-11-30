import Foundation

/// Pure helpers for treating Tailscale / Cloudflare / LAN hosts as one library
/// when the Navidrome username matches. Keeps downloads, hidden playlists, and
/// on-device listening history from vanishing after a host-only re-login.
enum LibraryIdentity {
    /// Prefer the LAN home host when set so away aliases share on-device caches.
    static func serverKey(serverURL: URL, homeURL: URL?) -> String {
        if let home = homeURL?.host, !home.isEmpty { return home }
        return serverURL.host ?? serverURL.absoluteString
    }

    static func userKey(serverKey: String, username: String) -> String {
        "\(serverKey)/\(username)"
    }

    static func usernamesMatch(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(
                b.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// Extract username from a `host/user` userKey.
    static func username(fromUserKey userKey: String) -> String? {
        guard let slash = userKey.lastIndex(of: "/") else { return nil }
        let name = String(userKey[userKey.index(after: slash)...])
        return name.isEmpty ? nil : name
    }

    /// Same classification as `PlaybackPreferences.isLocalNetworkHost` — kept
    /// here so identity helpers stay free of UI preference dependencies.
    static func isLocalNetworkHost(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".local") { return true }
        if lower.hasSuffix(".ts.net") || lower.hasSuffix(".tailscale.net") { return false }
        if lower.hasPrefix("100.") { return false }
        let parts = lower.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 127 { return true }
        return false
    }

    /// When the same person signs in via a different IP pathway, fold the new
    /// URLs into the existing account instead of minting a parallel identity.
    static func mergeHostAlias(existing: Account, incoming: Account) -> Account {
        var out = existing
        let existingLAN = isLocalNetworkHost(existing.serverURL.host)
        let incomingLAN = isLocalNetworkHost(incoming.serverURL.host)

        if existingLAN && !incomingLAN {
            // LAN-only account → now have an away URL.
            if out.homeURL == nil { out.homeURL = existing.serverURL }
            out.serverURL = incoming.serverURL
        } else if !existingLAN && incomingLAN {
            // Away account → logging in on LAN; keep away as Server.
            out.homeURL = incoming.serverURL
        } else if existingLAN && incomingLAN {
            out.serverURL = incoming.serverURL
            if out.homeURL == nil { out.homeURL = incoming.serverURL }
        } else {
            out.serverURL = incoming.serverURL
        }

        if let wishlist = incoming.wishlistURL {
            out.wishlistURL = wishlist
        }
        out.allowSelfSigned = incoming.allowSelfSigned
        if !incoming.customHeaders.isEmpty {
            out.customHeaders = incoming.customHeaders
        }
        return out
    }

    /// Pick the richest alternate serverKey to adopt (most download rows / files).
    static func preferredAlias(
        current: String,
        candidates: [(key: String, downloadCount: Int)]
    ) -> String? {
        candidates
            .filter { $0.key != current && $0.downloadCount > 0 }
            .max(by: { $0.downloadCount < $1.downloadCount })?
            .key
    }
}
