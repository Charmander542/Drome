import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// "Drome" in the share sheet: pick someone on the server, add a note,
/// and the song lands in their Home inbox.
struct SendHandoffView: View {
    let song: Song
    /// Called instead of `dismiss()` when hosted by a share-sheet activity,
    /// so the share sheet can finish and close itself.
    var onDone: (() -> Void)? = nil

    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @State private var people: [CompanionPerson] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var recipient: CompanionPerson?
    @State private var note = ""
    @State private var isSending = false
    @State private var sendError: String?
    @FocusState private var noteFocused: Bool

    static let noteLimit = 280

    /// Matches the companion's limit, which counts Unicode scalars (Go runes).
    static func length(_ text: String) -> Int { text.unicodeScalars.count }

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    RemoteImage(url: session.artworkURL(for: song, size: 96))
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .font(DromeTheme.rowTitle)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(song.displayArtist)
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                            .lineLimit(1)
                    }
                }
                .listRowBackground(Color.clear)
                .accessibilityElement(children: .combine)
            }

            Section("To") {
                if isLoading {
                    HStack {
                        ProgressView()
                        Text("Finding people…")
                            .foregroundStyle(DromeTheme.muted)
                    }
                    .listRowBackground(DromeTheme.elevated)
                } else if let loadError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(loadError)
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                        Button("Try Again") { Task { await load() } }
                            .foregroundStyle(DromeTheme.accent)
                    }
                    .listRowBackground(DromeTheme.elevated)
                } else if people.isEmpty {
                    Text("No one else on this server uses Boop yet. People show up here after they sign in to Boop with the companion set up.")
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .listRowBackground(DromeTheme.elevated)
                } else {
                    ForEach(people) { person in
                        Button {
                            recipient = person
                        } label: {
                            HStack {
                                Text(person.displayName)
                                    .foregroundStyle(.white)
                                Spacer()
                                if recipient == person {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(DromeTheme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .listRowBackground(DromeTheme.elevated)
                        .accessibilityAddTraits(recipient == person ? .isSelected : [])
                    }
                }
            }

            Section {
                TextField("Add a note (optional)", text: $note, axis: .vertical)
                    .lineLimit(2...5)
                    .focused($noteFocused)
                    .onChange(of: note) { _, value in
                        if Self.length(value) > Self.noteLimit {
                            var scalars = String.UnicodeScalarView()
                            scalars.append(contentsOf: value.unicodeScalars.prefix(Self.noteLimit))
                            note = String(scalars)
                        }
                    }
                    .listRowBackground(DromeTheme.elevated)
            } footer: {
                if Self.length(note) > Self.noteLimit - 40 {
                    Text("\(Self.noteLimit - Self.length(note)) characters left")
                }
            }

            if let sendError {
                Section {
                    Text(sendError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .listRowBackground(DromeTheme.elevated)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(DromeTheme.background)
        .navigationTitle("Send Song")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { finish() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isSending {
                    ProgressView()
                } else {
                    Button("Send") { Task { await send() } }
                        .disabled(recipient == nil)
                }
            }
        }
        .task { await load() }
    }

    private func finish() {
        if let onDone { onDone() } else { dismiss() }
    }

    private func load() async {
        guard let client = session.wishlist else {
            loadError = "Sending songs needs the companion server. Set it up in Settings."
            isLoading = false
            return
        }
        isLoading = true
        loadError = nil
        do {
            people = try await client.people()
            if people.count == 1 { recipient = people[0] }
        } catch {
            loadError = "Couldn't load people. \(error.localizedDescription)"
        }
        isLoading = false
    }

    private func send() async {
        guard let recipient, let client = session.wishlist else { return }
        isSending = true
        sendError = nil
        do {
            try await client.sendHandoff(
                song: song, to: recipient.username,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            finish()
        } catch {
            sendError = error.localizedDescription
            isSending = false
        }
    }
}
