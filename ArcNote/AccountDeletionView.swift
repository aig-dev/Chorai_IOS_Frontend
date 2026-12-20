import AuthenticationServices
import GoogleSignIn
import SwiftUI

struct AccountDeletionView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var flow: AccountDeletionFlow
    @State private var identifier = ""
    @State private var password = ""
    @State private var showConfirmation = false
    @State private var verification: Task<Void, Never>?
    @State private var providerAttempt: UUID?
    @State private var appleDelegate: AppleSignInDelegate?
    @State private var providerError: String?
    @FocusState private var focus: Field?

    private enum Field { case identifier, password }

    private let onDone: (() -> Void)?

    init(intent: AccountDeletionFlow.Intent, onDone: (() -> Void)? = nil) {
        self.onDone = onDone
        _flow = StateObject(wrappedValue: AccountDeletionFlow(intent: intent))
    }

    private var isRequest: Bool { flow.intent == .request }
    private var busy: Bool { flow.isBusy || providerAttempt != nil }
    private var account: String { identifier.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var decision: String { isRequest ? "Request deletion" : "Restore account" }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                switch flow.step {
                case .verify:
                    credentials
                case .review:
                    AuthEntryHeading(title: "Request account deletion?",
                                     subtitle: "You’re signed in as \(AuthManager.shared.userDisplayName).")
                    VStack(alignment: .leading, spacing: 20) {
                        Text("We’ll sign you out on all devices and turn off AI processing. Your account will be inactive. Your data will be kept during the 30-day recovery period.")
                        Text("To restore your account, choose Check deletion status on the sign-in screen before the deadline. After that, recovery won’t be available.")
                        AppleDeletionGuidance()
                        Text("If we can’t confirm the request, we’ll sign you out on this device while you check its status.")
                            .font(.footnote).foregroundStyle(ChoraiTheme.secondaryInk)
                    }
                case .pending(let deadline):
                    DeletionDeadline(deadline: deadline, expired: false)
                    Text("Restoring cancels this request. You’ll need to sign in again. AI processing stays off until you turn it back on.")
                case .expired(let deadline):
                    DeletionDeadline(deadline: deadline, expired: true)
                case .active:
                    AuthEntryHeading(title: "Account active", subtitle: "There’s no pending deletion request. You can sign in normally.")
                case .restored:
                    AuthEntryHeading(title: "Account restored", subtitle: "Sign in again to continue. AI processing stays off until you turn it back on.")
                        .accessibilityIdentifier("deletion.restored")
                }
            }
            .multilineTextAlignment(.leading)
            .padding(22)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            action.padding(.horizontal, 22).padding(.vertical, 12).background(ChoraiTheme.background)
        }
        .authEntryPage()
        .navigationTitle("Account deletion")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if let onDone {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onDone).disabled(flow.isBusy)
                }
            }
        }
        .navigationBarBackButtonHidden(flow.isBusy)
        .interactiveDismissDisabled(flow.isBusy)
        .alert(isRequest ? "Request account deletion?" : "Restore your account?", isPresented: $showConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button(decision, role: isRequest ? .destructive : nil) {
                Task { await flow.confirm() }
            }
        } message: {
            Text(isRequest ? "This signs you out on all devices. You’ll have 30 days to restore your account."
                           : "This cancels the deletion request. You’ll stay signed out.")
        }
        .onDisappear {
            verification?.cancel()
            providerAttempt = nil
            appleDelegate = nil
            password = ""
            flow.reset()
        }
    }

    private var credentials: some View {
        VStack(spacing: 16) {
            AuthEntryHeading(
                title: "Verify your identity",
                subtitle: isRequest
                    ? "Use this account’s sign-in method. You’ll review the request before submitting it."
                    : "Use your original sign-in method to check deletion status. This won’t sign you in or restore your account."
            )
            TextField("Email or phone number", text: $identifier)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .focused($focus, equals: .identifier)
                .submitLabel(.next)
                .onSubmit { focus = .password }
                .modifier(SignInFieldSurface(isFocused: focus == .identifier))
                .accessibilityIdentifier("deletion.identifier")
            SecureField("Password", text: $password)
                .textContentType(.password)
                .focused($focus, equals: .password)
                .submitLabel(.go)
                .onSubmit(verifyPassword)
                .modifier(SignInFieldSurface(isFocused: focus == .password))
                .accessibilityIdentifier("deletion.password")
            if let message = providerError ?? flow.error {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("deletion.error")
            }
            AuthProviderButtons(google: google, apple: apple, disabled: busy)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .disabled(busy)
    }

    @ViewBuilder
    private var action: some View {
        switch flow.step {
        case .verify:
            AuthPrimaryButton(title: "Verify", isLoading: busy, enabled: !account.isEmpty && !password.isEmpty,
                              loadingTitle: "Verifying…", identifier: "deletion.verify", action: verifyPassword)
        case .review:
            Button(role: .destructive) { showConfirmation = true } label: {
                Group {
                    if flow.isBusy { ProgressView("Checking request…") }
                    else { Text(decision).foregroundStyle(.red) }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(flow.isBusy)
            .buttonStyle(.bordered)
            .tint(.red)
            .accessibilityIdentifier("deletion.request")
        case .pending:
            AuthPrimaryButton(title: decision, isLoading: flow.isBusy, loadingTitle: "Restoring…",
                              identifier: "deletion.restore") { showConfirmation = true }
        default:
            AuthPrimaryButton(title: "Done", identifier: "deletion.done") {
                if let onDone { onDone() } else { dismiss() }
            }
        }
    }

    private func verifyPassword() {
        guard !busy, !account.isEmpty, !password.isEmpty else { return }
        verify(account.contains("@") ? .email(account, password) : .phone(account, password))
    }

    private func verify(_ credential: DeletionCredential) {
        focus = nil
        password = ""
        providerError = nil
        verification = Task { await flow.verify(credential) }
    }

    private func startProvider() -> UUID {
        let id = UUID()
        providerAttempt = id
        focus = nil
        password = ""
        providerError = nil
        return id
    }

    private func google() {
        guard !busy, var presenter = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController else { return }
        while let next = presenter.presentedViewController { presenter = next }
        let id = startProvider()
        GIDSignIn.sharedInstance.signIn(withPresenting: presenter) { result, error in
            let token = result?.user.idToken?.tokenString
            let cancelled = (error as? GIDSignInError)?.code == .canceled
            let success = error == nil
            DispatchQueue.main.async {
                if success { GIDSignIn.sharedInstance.signOut() }
                guard providerAttempt == id else { return }
                providerAttempt = nil
                if success, let token { verify(.google(token)) }
                else if !cancelled { providerError = "Couldn’t verify with Google. Try again." }
            }
        }
    }

    private func apple() {
        guard !busy else { return }
        let id = startProvider()
        appleDelegate = AppleSignInDelegate { result in
            DispatchQueue.main.async {
                guard providerAttempt == id else { return }
                providerAttempt = nil
                appleDelegate = nil
                if case .failure(let error) = result, (error as? ASAuthorizationError)?.code == .canceled { return }
                guard case .success(let auth) = result, let apple = auth.credential as? ASAuthorizationAppleIDCredential,
                      let bytes = apple.identityToken, let token = String(data: bytes, encoding: .utf8) else {
                    providerError = "Couldn’t verify with Apple. Try again."
                    return
                }
                let code = apple.authorizationCode.flatMap { String(data: $0, encoding: .utf8) }
                verify(.apple(token, authorizationCode: code))
            }
        }
        let controller = ASAuthorizationController(authorizationRequests: [ASAuthorizationAppleIDProvider().createRequest()])
        controller.delegate = appleDelegate
        controller.performRequests()
    }
}

private struct DeletionDeadline: View {
    let deadline: String
    let expired: Bool

    var body: some View {
        AuthEntryHeading(title: expired ? "Recovery period ended" : "Deletion requested",
                         subtitle: expired ? "Your account is inactive and can no longer be restored." : "Your account is inactive. You can restore it before the deadline below.")
        VStack(spacing: 6) {
            Text(expired ? "Recovery ended" : "Restore before")
                .font(.subheadline).foregroundStyle(ChoraiTheme.secondaryInk)
            Text(verbatim: deadline.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: " UTC"))
                .font(.headline.monospacedDigit())
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("deletion.deadline")
        }
    }
}

private struct AppleDeletionGuidance: View {
    var body: some View {
        Text("If you used Sign in with Apple, we’ll request revocation after the recovery period when we have a valid token. If Chorai is still listed then, [revoke access in your Apple Account](https://support.apple.com/102571).")
            .font(.footnote)
            .foregroundStyle(ChoraiTheme.secondaryInk)
    }
}

/// The receipt contains no credentials and outlives the old signed-in navigation stack.
struct AccountDeletionReceiptView: View {
    @State private var checking = false
    let notice: DeletionNotice
    let onDone: () -> Void

    var body: some View {
        if checking {
            AccountDeletionView(intent: .status, onDone: onDone)
        } else {
            receipt
        }
    }

    private var receipt: some View {
        ScrollView {
            VStack(spacing: 24) {
                switch notice {
                case .pending(let deadline): DeletionDeadline(deadline: deadline, expired: false)
                case .expired(let deadline): DeletionDeadline(deadline: deadline, expired: true)
                case .unconfirmed:
                    AuthEntryHeading(title: "Request unconfirmed", subtitle: "You’ve been signed out on this device. Verify your identity to check whether the request went through.")
                }
                Text("From the sign-in screen, choose Check deletion status and verify your identity.")
                    .font(.subheadline).foregroundStyle(ChoraiTheme.secondaryInk)
                    .multilineTextAlignment(.center)
                if notice != .unconfirmed { AppleDeletionGuidance() }
                Button("Check deletion status") { checking = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("deletion.check")
            }
            .padding(22)
        }
        .safeAreaInset(edge: .bottom) {
            AuthPrimaryButton(title: "Done", identifier: "deletion.done", action: onDone)
                .padding(.horizontal, 22).padding(.vertical, 12)
        }
        .authEntryPage()
        .navigationTitle("Account deletion")
        .navigationBarTitleDisplayMode(.inline)
    }
}
