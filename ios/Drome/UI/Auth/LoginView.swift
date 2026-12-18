import SwiftUI

/// Aura-inspired Connect screen: aurora wash, frosted icon fields, white Connect CTA.
struct LoginView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var serverURL = "https://"
    @State private var username = ""
    @State private var password = ""
    @State private var wishlistURL = ""
    @State private var allowSelfSigned = false
    @State private var showAdvanced = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var showSavedAccounts = false
    @State private var signInTask: Task<Void, Never>?
    @State private var appeared = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case server, user, password, wishlist
    }

    private var accessibilityLayout: Bool { dynamicTypeSize.isAccessibilitySize }

    private var canSubmit: Bool {
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
            && normalizedURL(serverURL) != nil
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AccentAurora(appeared: appeared)
                    .contentShape(Rectangle())
                    .onTapGesture { focusedField = nil }

                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 0) {
                                header
                                    .padding(.top, accessibilityLayout ? 28 : 48)
                                    .padding(.bottom, 20)

                                // Demo is the unauthenticated try-path — not on Home.
                                demoEntry
                                    .padding(.horizontal, 28)
                                    .padding(.bottom, 22)

                                formFields
                                    .padding(.horizontal, 28)

                                if isWorking {
                                    HStack(spacing: 10) {
                                        ProgressView().tint(.white)
                                        Text("Connecting…")
                                            .font(.callout)
                                            .foregroundStyle(.white.opacity(0.7))
                                    }
                                    .padding(.top, 20)
                                }

                                if let errorMessage {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.red)
                                        Text(errorMessage)
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.85))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.horizontal, 28)
                                    .padding(.top, 16)
                                    .id("loginError")
                                }

                                advancedSection
                                    .padding(.horizontal, 28)
                                    .padding(.top, 18)

                                if !env.accounts.accounts.isEmpty {
                                    Button {
                                        showSavedAccounts = true
                                    } label: {
                                        Label("Saved accounts", systemImage: "person.2")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white.opacity(0.65))
                                    }
                                    .padding(.top, 22)
                                    .accessibilityIdentifier("drome.login.saved-accounts")
                                }

                                Color.clear
                                    .frame(height: accessibilityLayout ? 160 : 96)
                                    .accessibilityHidden(true)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .scrollIndicators(.hidden)
                        .onChange(of: focusedField) { _, newValue in
                            guard let newValue else { return }
                            scrollFieldIntoView(newValue, proxy: proxy)
                        }
                        .onChange(of: errorMessage) { _, newValue in
                            guard newValue != nil else { return }
                            withAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo("loginError", anchor: .center)
                            }
                        }
                    }

                    connectChrome
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .accessibilityIdentifier("drome.login.screen")
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSavedAccounts) {
            AccountSwitcherSheet()
                .environmentObject(env)
                .presentationDetents([.medium, .large])
                .accessibilityIdentifier("drome.accounts.sheet")
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.1)) { appeared = true }
        }
        .onDisappear { cancelSignIn() }
    }

    // MARK: - Chrome

    private var header: some View {
        VStack(spacing: 8) {
            lockup

            Text("Connect your Navidrome server, or tap Try the public demo below (demo.navidrome.org).")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity)
    }

    /// The launch intro's lockup, smaller: its mark over the "boop" wordmark
    /// (Comfortaa Bold), the word exactly as wide as the mark and the same gap
    /// between them, so sign-in picks up where the intro fades out. Fixed size,
    /// like a logo; the word keeps the width the old all-caps title had.
    private var lockup: some View {
        let size: CGFloat = accessibilityLayout ? 40 : 36
        let font = UIFont(name: LaunchSplashView.wordmarkFont, size: size)
            ?? .systemFont(ofSize: size, weight: .bold)
        let scale = LaunchSplashView.inkBounds(of: LaunchSplashView.wordmark, font: font).width
            / (LaunchSplashView.markInk.max - LaunchSplashView.markInk.min)
        return VStack(spacing: LaunchSplashView.gap * scale) {
            if let mark = Self.mark {
                Image(uiImage: mark)
                    .resizable()
                    .frame(width: LaunchSplashView.logoSize * scale,
                           height: LaunchSplashView.logoSize * scale)
                    // Only the bars take up room; the rest of the image is clear.
                    .frame(height: LaunchSplashView.markHeight * scale)
                    .accessibilityHidden(true)
            }
            Text(LaunchSplashView.wordmark)
                .font(.custom(LaunchSplashView.wordmarkFont, fixedSize: size))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
        }
    }

    /// The intro's mark on a clear background (the launch image is white on black).
    private static let mark = LaunchSplashView.markImage()

    /// Public playground entry — lives here (pre-session), not on Home.
    private var demoEntry: some View {
        Button {
            fillPublicDemo()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(DromeTheme.accent)
                    .frame(width: 28, alignment: .center)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Try the public demo")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("One tap · demo / demo · full library streaming")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.45))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.35))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                Color.white.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .disabled(isWorking)
        .accessibilityIdentifier("drome.login.try-demo")
    }

    private var formFields: some View {
        VStack(spacing: 14) {
            iconField(
                icon: "link",
                placeholder: "Server URL",
                text: $serverURL,
                field: .server,
                keyboard: .URL,
                contentType: .URL,
                submitLabel: .next
            )
            iconField(
                icon: "person",
                placeholder: "Username",
                text: $username,
                field: .user,
                keyboard: .default,
                contentType: .username,
                submitLabel: .next
            )
            iconSecureField(placeholder: "Password", text: $password)
        }
    }

    @ViewBuilder
    private var advancedSection: some View {
        Button {
            withAnimation(.easeOut(duration: 0.22)) { showAdvanced.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text(showAdvanced ? "Hide options" : "More options")
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(showAdvanced ? 180 : 0))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white.opacity(0.45))
        }
        .buttonStyle(.plain)

        if showAdvanced {
            VStack(spacing: 14) {
                iconField(
                    icon: "heart",
                    placeholder: "Wishlist server (optional)",
                    text: $wishlistURL,
                    field: .wishlist,
                    keyboard: .URL,
                    contentType: .URL,
                    submitLabel: .go
                )
                Toggle(isOn: $allowSelfSigned) {
                    Text("Allow self-signed certificate")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .tint(DromeTheme.accent)
                .padding(.horizontal, 4)
            }
            .padding(.top, 8)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private var connectChrome: some View {
        VStack(spacing: 10) {
            if isWorking {
                Button(role: .cancel, action: cancelSignIn) {
                    Text("Cancel")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.white.opacity(0.12))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .accessibilityLabel("Cancel sign in")
            }

            Button(action: signIn) {
                Group {
                    if isWorking {
                        HStack(spacing: 8) {
                            ProgressView().tint(.black)
                            Text("Connecting…")
                                .font(.headline)
                        }
                    } else {
                        Text("Connect")
                            .font(.headline)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(canSubmit && !isWorking ? Color.white : Color.white.opacity(0.2))
                .foregroundStyle(canSubmit && !isWorking ? Color.black : Color.white.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .disabled(isWorking || !canSubmit)
            .accessibilityLabel(isWorking ? "Connecting" : "Sign In")
            .accessibilityIdentifier("drome.login.sign-in")
        }
        .padding(.horizontal, 28)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(
            LinearGradient(
                colors: [.clear, Color.black.opacity(0.55), Color.black.opacity(0.85)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - Fields

    private func iconField(
        icon: String,
        placeholder: String,
        text: Binding<String>,
        field: Field,
        keyboard: UIKeyboardType,
        contentType: UITextContentType?,
        submitLabel: SubmitLabel
    ) -> some View {
        let isValid = isFieldValid(field)
        return HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 20)
            TextField("", text: text, prompt: Text(placeholder).foregroundStyle(.white.opacity(0.35)))
                .font(.body)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(contentType)
                .submitLabel(submitLabel)
                .foregroundStyle(.white)
                .tint(.white)
                .focused($focusedField, equals: field)
                .accessibilityLabel(placeholder)
                .onSubmit { advanceFocus(from: field) }
            if !text.wrappedValue.isEmpty && isValid {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.green.opacity(0.8))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.white.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .id(field)
    }

    private func isFieldValid(_ field: Field) -> Bool {
        switch field {
        case .server:
            return normalizedURL(serverURL) != nil
        case .user:
            return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .password:
            return !password.isEmpty
        case .wishlist:
            return wishlistURL.isEmpty || normalizedURL(wishlistURL) != nil
        }
    }

    private func iconSecureField(placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "lock")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 20)
            SecureField("", text: text, prompt: Text(placeholder).foregroundStyle(.white.opacity(0.35)))
                .font(.body)
                .textContentType(.password)
                .submitLabel(.go)
                .foregroundStyle(.white)
                .tint(.white)
                .focused($focusedField, equals: .password)
                .accessibilityLabel(placeholder)
                .onSubmit { advanceFocus(from: .password) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.white.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .id(Field.password)
    }

    private func scrollFieldIntoView(_ field: Field, proxy: ScrollViewProxy) {
        let anchorY: CGFloat = (field == .wishlist && accessibilityLayout) ? 0.08 : 0.2
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo(field, anchor: UnitPoint(x: 0.5, y: anchorY))
            }
        }
    }

    private func advanceFocus(from field: Field) {
        switch field {
        case .server: focusedField = .user
        case .user: focusedField = .password
        case .password:
            if showAdvanced {
                focusedField = .wishlist
            } else {
                focusedField = nil
                if canSubmit && !isWorking { signIn() }
            }
        case .wishlist:
            focusedField = nil
            if canSubmit && !isWorking { signIn() }
        }
    }

    private func fillPublicDemo() {
        serverURL = Account.publicDemoServerURL.absoluteString
        username = Account.publicDemoUsername
        password = Account.publicDemoPassword
        wishlistURL = ""
        allowSelfSigned = false
        showAdvanced = false
        errorMessage = nil
        signIn()
    }

    private func signIn() {
        guard let server = normalizedURL(serverURL) else {
            errorMessage = "Enter a valid server URL, e.g. http://192.168.1.10:4533"
            return
        }
        // Demo / streaming-only: never attach a companion URL.
        let isDemoHost = (server.host ?? "").lowercased() == "demo.navidrome.org"
        let wishlist = (!isDemoHost
                        && !wishlistURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            ? normalizedURL(wishlistURL)
            : nil

        signInTask?.cancel()
        isWorking = true
        errorMessage = nil
        focusedField = nil

        let account = Account(
            serverURL: server,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            allowSelfSigned: allowSelfSigned,
            wishlistURL: wishlist
        )

        signInTask = Task {
            let client = SubsonicClient(account: account, password: password)
            do {
                try await client.ping()
                guard !Task.isCancelled else { return }
                env.signIn(account: account, password: password)
            } catch is CancellationError {
            } catch let urlError as URLError where urlError.code == .cancelled {
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                }
            }
            if !Task.isCancelled {
                isWorking = false
            }
            signInTask = nil
        }
    }

    private func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        isWorking = false
    }

    private func normalizedURL(_ raw: String) -> URL? {
        ServerURLNormalization.normalize(raw)
    }
}

struct AccountSwitcherSheet: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        sheetContent.macSheetSize(width: 460, height: 520)
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            List {
                ForEach(env.accounts.accounts) { account in
                    Button {
                        env.activate(account)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.username)
                                    .foregroundStyle(.white)
                                Text(account.serverURL.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(DromeTheme.muted)
                            }
                            Spacer()
                            if account.id == env.accounts.activeAccountID {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(DromeTheme.accent)
                            }
                        }
                    }
                    .listRowBackground(DromeTheme.elevated)
                }
                .onDelete { offsets in
                    for index in offsets {
                        env.remove(env.accounts.accounts[index])
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(DromeTheme.background)
            .navigationTitle("Accounts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
