import Combine
import Foundation

enum DeletionCredential {
    case email(String, String)
    case phone(String, String)
    case google(String)
    case apple(String, authorizationCode: String? = nil)

    var fields: [String: String] {
        switch self {
        case let .email(email, password): ["email": email, "password": password]
        case let .phone(phone, password): ["credential_type": "phone", "phone": phone, "password": password]
        case let .google(token): ["id_token": token]
        case let .apple(token, _): ["identity_token": token]
        }
    }
}

struct AccountDeletionStatus: Decodable {
    enum State: String, Decodable { case active, pending, expired }
    let state: State
    let accountID: String
    let proof: String?
    let requestID: UUID?
    let recoverUntil: String?

    enum CodingKeys: String, CodingKey {
        case state, proof
        case accountID = "account_id"
        case requestID = "request_id"
        case recoverUntil = "recover_until"
    }
}

enum AccountDeletionRequest {
    case verify(DeletionCredential)
    case status(proof: String)
    case apply(proof: String, requestID: UUID, session: String, appleAuthorizationCode: String? = nil)
    case restore(proof: String, requestID: UUID)
}

enum DeletionNotice: Equatable {
    case pending(String)
    case expired(String)
    case unconfirmed
}

@MainActor
final class AccountDeletionFlow: ObservableObject {
    enum Intent { case request, status }
    enum Step: Equatable {
        case verify, review
        case pending(String), expired(String)
        case active, restored
    }

    @Published private(set) var step: Step = .verify
    @Published private(set) var error: String?
    @Published private(set) var isBusy = false

    let intent: Intent
    private let auth = AuthManager.shared
    private let network: NetworkManager
    private let generation: UInt64
    private var verified: AccountDeletionStatus?
    private var appleAuthorizationCode: String?

    init(intent: Intent, network: NetworkManager = .shared) {
        self.intent = intent
        self.network = network
        generation = auth.sessionGeneration
    }

    private var isCurrent: Bool { auth.sessionGeneration == generation }

    // Only a request UUID survives a lost response. Credentials never enter this store.
    private func key(for accountID: String) -> String {
        "account-deletion.\(APIConfiguration.baseURL).\(accountID)"
    }

    func verify(_ credential: DeletionCredential) async {
        guard isCurrent, !isBusy, step == .verify else { return }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            let result = try await network.accountDeletion(.verify(credential))
            guard isCurrent, !Task.isCancelled else { return }
            if intent == .request && result.accountID != auth.currentUser?.id {
                error = "Verify the account you’re signed in to."
                return
            }
            guard result.proof?.isEmpty == false else { throw NetworkError.decodingError }
            if result.state != .active && result.accountID == auth.currentUser?.id {
                // A cached login can still have a local note grant after remote revocation.
                auth.finishAccountDeletion(result.notice)
                return
            }
            switch result.state {
            case .active where intent == .request:
                guard auth.isAuthenticated, auth.sessionPhase != .needsLogin else {
                    error = "Sign in again before requesting account deletion."
                    return
                }
                if case let .apple(_, code) = credential { appleAuthorizationCode = code }
                verified = result
                step = .review
            case .active:
                step = .active
            case .pending:
                guard let deadline = result.recoverUntil else { throw NetworkError.decodingError }
                verified = result
                step = .pending(deadline)
            case .expired:
                guard let deadline = result.recoverUntil else { throw NetworkError.decodingError }
                step = .expired(deadline)
            }
        } catch {
            guard isCurrent, !Task.isCancelled else { return }
            self.error = "Couldn’t verify this account. Check your details and try again."
        }
    }

    func reset() {
        appleAuthorizationCode = nil
        verified = nil
        step = .verify
        error = nil
    }

    func confirm() async {
        guard isCurrent, !isBusy, let verified, let proof = verified.proof else { return }
        isBusy = true
        self.verified = nil
        let code = appleAuthorizationCode
        appleAuthorizationCode = nil
        defer { isBusy = false }
        switch (intent, step) {
        case (.request, .review):
            await apply(verified, proof: proof, appleAuthorizationCode: code)
        case let (.status, .pending(deadline)):
            guard let id = verified.requestID else { return }
            await restore(verified.accountID, id: id, proof: proof, deadline: deadline)
        default: break
        }
    }

    private func restore(_ accountID: String, id: UUID, proof: String, deadline: String) async {
        let status: AccountDeletionStatus?
        do {
            status = try await network.accountDeletion(.restore(proof: proof, requestID: id))
        } catch NetworkError.api(410, "ACCOUNT_DELETION_EXPIRED", _, _) {
            guard isCurrent else { return }
            step = .expired(deadline)
            return
        } catch {
            guard isCurrent else { return }
            status = try? await network.accountDeletion(.status(proof: proof))
        }
        guard isCurrent else { return }
        if let status, status.accountID == accountID, status.requestID == id {
            switch status.state {
            case .active:
                step = .restored
                return
            case .expired:
                step = .expired(deadline)
                return
            case .pending: break
            }
        }
        step = .verify
        error = "Couldn’t confirm restoration. Verify again to check the current status."
    }

    private func apply(_ verified: AccountDeletionStatus, proof: String, appleAuthorizationCode: String?) async {
        guard auth.currentUser?.id == verified.accountID,
              let session = auth.beginAccountDeletion() else { return }
        let defaults = UserDefaults.standard
        let key = key(for: verified.accountID)
        let prior = defaults.string(forKey: key).flatMap(UUID.init(uuidString:))
        let id = (prior == verified.requestID ? nil : prior) ?? UUID()
        defaults.set(id.uuidString, forKey: key)
        let status: AccountDeletionStatus?
        var rejected = false
        do {
            let receipt = try await network.accountDeletion(.apply(
                proof: proof, requestID: id, session: session, appleAuthorizationCode: appleAuthorizationCode
            ))
            guard receipt.accountID == verified.accountID, receipt.requestID == id,
                  receipt.state != .active else { throw NetworkError.decodingError }
            status = receipt
        } catch {
            guard auth.isRequestingDeletion, auth.authToken == session else { return }
            if case NetworkError.api(let code, _, _, _) = error {
                rejected = (400..<500).contains(code) && code != 408
            }
            status = try? await network.accountDeletion(.status(proof: proof))
        }
        guard auth.isRequestingDeletion, auth.authToken == session else { return }
        guard let status, status.accountID == verified.accountID else {
            auth.finishAccountDeletion(.unconfirmed)
            return
        }
        if status.state == .active && rejected && isCurrent {
            auth.finishAccountDeletion(nil)
            step = .verify
            error = "The request was declined. Verify your account and try again."
            return
        }
        if status.requestID == id { defaults.removeObject(forKey: key) }
        auth.finishAccountDeletion(status.notice)
    }
}

private extension AccountDeletionStatus {
    var notice: DeletionNotice {
        guard let recoverUntil else { return .unconfirmed }
        switch state {
        case .pending: return .pending(recoverUntil)
        case .expired: return .expired(recoverUntil)
        case .active: return .unconfirmed
        }
    }
}
