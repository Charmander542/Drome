// The tvOS app compiles this folder too and has no Concerts page.
#if os(iOS) || os(macOS)
import SwiftUI

/// Settings ▸ Concerts: a Ticketmaster key for Listen ▸ Concerts, so every
/// show near the listener turns up instead of only MusicBrainz's festivals
/// and big tours.
struct SettingsConcertsView: View {
    @EnvironmentObject private var session: AppSession
    @ObservedObject private var finder = ConcertFinder.shared
    @State private var draft = ""
    @State private var savedKey: String?
    @State private var checking = false
    @State private var note: String?
    @FocusState private var fieldFocused: Bool

    private static let signUp = URL(string: "https://developer.ticketmaster.com/")!

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: status.symbol)
                        .foregroundStyle(DromeTheme.accent)
                        .frame(width: 28)
                    Text(status.text)
                        .foregroundStyle(.white)
                }
                .accessibilityElement(children: .combine)
            } header: {
                Text("Shows come from")
            } footer: {
                Text("Boop asks your companion server first, then uses the key on this iPhone. Without either, MusicBrainz fills in: no key needed, but mostly festivals and big tours.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                if let savedKey {
                    HStack {
                        Text("Your key")
                            .foregroundStyle(.white)
                        Spacer()
                        Text("•••• \(String(savedKey.suffix(4)))")
                            .font(.body.monospaced())
                            .foregroundStyle(DromeTheme.muted)
                    }
                    .accessibilityElement(children: .combine)
                    Button("Remove Key", role: .destructive) {
                        remove()
                    }
                } else {
                    HStack(spacing: 10) {
                        SecureField("Paste your Consumer Key", text: $draft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($fieldFocused)
                            .submitLabel(.done)
                            .onSubmit { Task { await save() } }
                        PasteButton(payloadType: String.self) { strings in
                            let pasted = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            Task { @MainActor in draft = pasted }
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                    }
                    Button {
                        Task { await save() }
                    } label: {
                        HStack {
                            Text("Save Key")
                                .foregroundStyle(DromeTheme.accent)
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }
                    .disabled(trimmedDraft.isEmpty || checking)
                }
                if let note {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(DromeTheme.muted)
                }
                Link(destination: Self.signUp) {
                    Label("Get a free key", systemImage: "arrow.up.right.square")
                        .foregroundStyle(DromeTheme.accent)
                }
            } header: {
                Text("Ticketmaster key")
            } footer: {
                Text("Sign up at developer.ticketmaster.com, open My Apps, and copy the Consumer Key. It stays in this iPhone's Keychain and only goes to Ticketmaster.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Text("DROME_TICKETMASTER_API_KEY")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
            } header: {
                Text("Companion server")
            } footer: {
                Text(session.account.wishlistURL == nil
                    ? "Run a companion server? Set this there and everyone on it gets shows near them, no key of their own needed."
                    : "Set this on your companion server and everyone on it gets shows near them, no key of their own needed.")
            }
            .listRowBackground(DromeTheme.elevated)
        }
        .settingsListPage()
        .navigationTitle("Concerts")
        .onAppear {
            savedKey = ConcertFinder.deviceKey
        }
    }

    private var status: (symbol: String, text: String) {
        if finder.source == .companion || finder.companionHasKey == true {
            return ("server.rack", "Your companion server's Ticketmaster key")
        }
        if savedKey != nil {
            return finder.keyRejected
                ? ("exclamationmark.triangle", "Ticketmaster didn't accept your key")
                : ("ticket", "Your Ticketmaster key")
        }
        return ("music.note.list", "MusicBrainz: festivals and big tours")
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Checks the key with one small search before keeping it, so a pasted
    /// Consumer Secret (the other half of the pair) is caught here.
    private func save() async {
        let key = trimmedDraft
        guard !key.isEmpty, !checking else { return }
        checking = true
        let answer = await finder.check(key: key)
        checking = false
        switch answer {
        case .rejected:
            note = "Ticketmaster didn't accept that key. Copy the Consumer Key, not the Consumer Secret."
            return
        case .works:
            note = "Saved. Ticketmaster took it."
        case .unreachable:
            note = "Saved. Couldn't reach Ticketmaster to check it just now."
        }
        ConcertFinder.saveKey(key)
        savedKey = key
        draft = ""
        fieldFocused = false
        finder.keyChanged()
    }

    private func remove() {
        ConcertFinder.removeKey()
        savedKey = nil
        note = "Removed. Concerts come from MusicBrainz unless your companion server has a key."
        finder.keyChanged()
    }
}
#endif
