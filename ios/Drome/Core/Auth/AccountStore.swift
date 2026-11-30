import Foundation

/// Persists saved accounts (metadata in UserDefaults, passwords in Keychain)
/// and tracks which one is active.
@MainActor
final class AccountStore: ObservableObject {
    private static let accountsKey = "drome.accounts"
    private static let activeKey = "drome.activeAccount"

    @Published private(set) var accounts: [Account] = []
    @Published private(set) var activeAccountID: UUID?

    var activeAccount: Account? {
        accounts.first { $0.id == activeAccountID }
    }

    init() {
        load()
        for account in accounts {
            if let password = password(for: account) {
                Keychain.set(password, for: passwordKey(account))
            }
        }
        #if os(iOS)
        MessagesShareBridge.syncAccounts(accounts, activeID: activeAccountID)
        #endif
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.accountsKey),
           let decoded = try? JSONDecoder().decode([Account].self, from: data) {
            accounts = decoded
        }
        if let raw = UserDefaults.standard.string(forKey: Self.activeKey) {
            activeAccountID = UUID(uuidString: raw)
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: Self.accountsKey)
        }
        UserDefaults.standard.set(activeAccountID?.uuidString, forKey: Self.activeKey)
        #if os(iOS)
        MessagesShareBridge.syncAccounts(accounts, activeID: activeAccountID)
        #endif
    }

    func add(_ account: Account, password: String) {
        // Same Navidrome username via a different host must not mint a second
        // identity — that orphaned downloads / hidden playlists / listening.
        if let index = accounts.firstIndex(where: {
            LibraryIdentity.usernamesMatch($0.username, account.username)
        }) {
            let merged = LibraryIdentity.mergeHostAlias(
                existing: accounts[index], incoming: account)
            Keychain.set(password, for: passwordKey(merged))
            accounts[index] = merged
            accounts.removeAll {
                $0.id != merged.id && LibraryIdentity.usernamesMatch($0.username, merged.username)
            }
            persist()
            return
        }
        Keychain.set(password, for: passwordKey(account))
        accounts.removeAll {
            $0.serverURL == account.serverURL
                && LibraryIdentity.usernamesMatch($0.username, account.username)
        }
        accounts.append(account)
        persist()
    }

    /// Account stored after `add` (merged host alias when username matched).
    func storedAccount(matchingUsername username: String) -> Account? {
        accounts.first { LibraryIdentity.usernamesMatch($0.username, username) }
    }

    /// Collapse duplicate same-username accounts (LAN + Tailscale logins) into
    /// one identity so `serverKey` / downloads / hidden playlists reunite.
    func reconcileUsernameAliases(active: Account) -> Account {
        let siblings = accounts.filter {
            $0.id != active.id
                && LibraryIdentity.usernamesMatch($0.username, active.username)
        }
        guard !siblings.isEmpty else { return active }

        // Prefer an existing row that already has a homeURL / LAN server as base.
        var merged = siblings.first { $0.homeURL != nil }
            ?? siblings.first {
                LibraryIdentity.isLocalNetworkHost($0.serverURL.host)
            }
            ?? siblings[0]
        for other in siblings where other.id != merged.id {
            merged = LibraryIdentity.mergeHostAlias(existing: merged, incoming: other)
        }
        merged = LibraryIdentity.mergeHostAlias(existing: merged, incoming: active)

        if let password = password(for: active) ?? password(for: merged) {
            Keychain.set(password, for: passwordKey(merged))
        }
        for leftover in siblings + [active] where leftover.id != merged.id {
            Keychain.delete(passwordKey(leftover))
        }
        accounts.removeAll {
            LibraryIdentity.usernamesMatch($0.username, merged.username)
        }
        accounts.append(merged)
        activeAccountID = merged.id
        persist()
        return merged
    }

    func update(_ account: Account) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index] = account
        persist()
    }

    func remove(_ account: Account) {
        Keychain.delete(passwordKey(account))
        accounts.removeAll { $0.id == account.id }
        if activeAccountID == account.id {
            activeAccountID = accounts.first?.id
        }
        persist()
    }

    func setActive(_ account: Account?) {
        activeAccountID = account?.id
        persist()
    }

    func password(for account: Account) -> String? {
        Keychain.get(passwordKey(account))
    }

    private func passwordKey(_ account: Account) -> String {
        "drome.password.\(account.id.uuidString)"
    }
}
