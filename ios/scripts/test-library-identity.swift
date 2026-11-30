import Foundation

// Compiles against LibraryIdentity.swift + PlaybackPreferences.isLocalNetworkHost.
// Run: ios/scripts/run-library-identity-tests.sh

@main
enum LibraryIdentityTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ message: String) {
        if cond {
            print("PASS  \(message)")
        } else {
            failures += 1
            print("FAIL  \(message)")
        }
    }

    static func main() {
        print("=== serverKey prefers home LAN host ===")
        let lan = URL(string: "http://192.168.8.193:4533")!
        let away = URL(string: "http://nas.tailxyz.ts.net:4533")!
        expect(
            LibraryIdentity.serverKey(serverURL: away, homeURL: lan) == "192.168.8.193",
            "home URL wins over Tailscale server")
        expect(
            LibraryIdentity.serverKey(serverURL: away, homeURL: nil) == "nas.tailxyz.ts.net",
            "away host used when home unset")
        expect(
            LibraryIdentity.userKey(serverKey: "192.168.8.193", username: "cvanhook")
                == "192.168.8.193/cvanhook",
            "userKey is host/username")

        print("=== username match ===")
        expect(LibraryIdentity.usernamesMatch("cvanhook", "CVanHook"), "case-insensitive")
        expect(!LibraryIdentity.usernamesMatch("cvanhook", "other"), "different users diverge")
        expect(
            LibraryIdentity.username(fromUserKey: "192.168.8.193/cvanhook") == "cvanhook",
            "parse username from userKey")

        print("=== merge LAN → away ===")
        let existingLAN = Account(serverURL: lan, username: "cvanhook")
        let incomingAway = Account(serverURL: away, username: "cvanhook",
                                   wishlistURL: URL(string: "http://nas.tailxyz.ts.net:4534"))
        let merged = LibraryIdentity.mergeHostAlias(
            existing: existingLAN, incoming: incomingAway)
        expect(merged.homeURL?.host == "192.168.8.193", "LAN preserved as home")
        expect(merged.serverURL.host == "nas.tailxyz.ts.net", "away becomes Server")
        expect(
            LibraryIdentity.serverKey(serverURL: merged.serverURL, homeURL: merged.homeURL)
                == "192.168.8.193",
            "merged account keeps LAN serverKey")
        expect(merged.wishlistURL?.port == 4534, "wishlist carried over")
        expect(merged.id == existingLAN.id, "keeps existing account id")

        print("=== merge away → LAN login ===")
        let existingAway = Account(serverURL: away, username: "cvanhook")
        let incomingLAN = Account(serverURL: lan, username: "cvanhook")
        let merged2 = LibraryIdentity.mergeHostAlias(
            existing: existingAway, incoming: incomingLAN)
        expect(merged2.serverURL.host == "nas.tailxyz.ts.net", "away Server kept")
        expect(merged2.homeURL?.host == "192.168.8.193", "LAN stored as home")

        print("=== preferred alias ===")
        expect(
            LibraryIdentity.preferredAlias(
                current: "nas.tailxyz.ts.net",
                candidates: [
                    (key: "nas.tailxyz.ts.net", downloadCount: 0),
                    (key: "192.168.8.193", downloadCount: 40),
                    (key: "empty", downloadCount: 0),
                ]) == "192.168.8.193",
            "richest non-current alias wins")
        expect(
            LibraryIdentity.preferredAlias(
                current: "192.168.8.193",
                candidates: [(key: "other", downloadCount: 0)]) == nil,
            "no alias when none have downloads")

        print("")
        if failures == 0 {
            print("All library identity simulations passed.")
        } else {
            print("\(failures) simulation(s) failed.")
            fatalError("library identity tests failed")
        }
    }
}
