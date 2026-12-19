import SwiftUI

struct AIConsentChoice: Codable, Sendable {
    struct Notice: Codable, Sendable {
        struct Receiver: Codable, Sendable, Identifiable {
            let id: String
            let name: String
            let policy_url: String

            var policyURL: URL? {
                guard let url = URL(string: policy_url), url.scheme == "https",
                      url.host != nil, url.user == nil, url.password == nil else { return nil }
                return url
            }
        }

        let available: Bool
        let digest: String?
        let title: String?
        let summary: String?
        let data_categories: [String]?
        let receivers: [Receiver]?

        var isComplete: Bool {
            guard available, let digest, digest.count == 64, digest.allSatisfy(\.isHexDigit),
                  let title, !title.isEmpty, let summary, !summary.isEmpty,
                  let data_categories, !data_categories.isEmpty, data_categories.allSatisfy({ !$0.isEmpty }),
                  let receivers, !receivers.isEmpty else { return false }
            return receivers.allSatisfy { !$0.id.isEmpty && !$0.name.isEmpty && $0.policyURL != nil }
        }
    }

    struct State: Codable, Sendable {
        let decision_id: String?
        let revision: UInt64
        let enabled: Bool
        let notice_digest: String?
    }

    let notice: Notice
    let state: State
    let effective: Bool
    let pending: Bool
    let needs_reconsent: Bool

    var allowsProcessing: Bool {
        effective && !pending && !needs_reconsent && state.enabled && state.revision > 0
            && notice.isComplete && notice.digest == state.notice_digest
    }
}

struct AIConsentChange: Codable, Sendable, Equatable {
    let change_id: String
    let expected_revision: UInt64
    let enabled: Bool
    let notice_digest: String
}

struct AIConsentReceipt: Codable, Sendable {
    let decision: AIConsentChoice.State
    let current: AIConsentChoice.State
    let replayed: Bool
}

/// The only persisted value is a change awaiting its receipt. A grant is
/// always checked online at the time of a requested action.
@MainActor
final class AIConsentFlow: ObservableObject {
    @Published private(set) var choice: AIConsentChoice?
    @Published private(set) var pendingChange: AIConsentChange?
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published var showing = false

    private let network: NetworkManager
    private let isCurrent: @MainActor @Sendable () -> Bool
    private let pendingKey: String
    private var action: ((Bool) -> Void)?

    init(network: NetworkManager = .shared) {
        self.network = network
        let actorID = AuthManager.shared.currentUser?.id
        let check = network.captureSessionCheck()
        isCurrent = { check() && actorID?.isEmpty == false && actorID == AuthManager.shared.currentUser?.id }
        pendingKey = "chorai.ai-change.\(APIConfiguration.baseURL).\(actorID ?? "")"
        pendingChange = savedChange()
    }

    private func savedChange() -> AIConsentChange? {
        guard let data = UserDefaults.standard.data(forKey: pendingKey) else { return nil }
        return try? JSONDecoder().decode(AIConsentChange.self, from: data)
    }

    func request(_ completion: @escaping (Bool) -> Void) async {
        guard !busy, action == nil, isCurrent() else { completion(false); return }
        action = completion
        await refresh()
        guard action != nil, isCurrent(), !Task.isCancelled else { cancel(); return }
        if choice?.allowsProcessing == true, pendingChange == nil {
            finish(true)
        } else {
            showing = true
        }
    }

    func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        pendingChange = savedChange()
        error = nil
        do {
            let value = try await network.aiConsent(admission: isCurrent)
            guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
            choice = value
            pendingChange = savedChange()
        } catch {
            choice = nil
            self.error = "Couldn’t check AI processing. Your input is unchanged."
        }
    }

    func choose(_ enabled: Bool) async {
        guard !busy, isCurrent(), let choice, pendingChange == nil,
              !enabled || (choice.notice.isComplete && !choice.pending) else { return }
        if let existing = savedChange() { pendingChange = existing; return }
        let change = AIConsentChange(change_id: UUID().uuidString.lowercased(),
            expected_revision: choice.state.revision, enabled: enabled,
            notice_digest: enabled ? choice.notice.digest ?? "" : "")
        guard let data = try? JSONEncoder().encode(change) else { return }
        UserDefaults.standard.set(data, forKey: pendingKey)
        pendingChange = change
        await retry()
    }

    func retry() async {
        guard !busy, isCurrent(), let change = pendingChange else { return }
        guard savedChange() == change else { await refresh(); return }
        busy = true
        error = nil
        var conflicted = false
        do {
            let receipt = try await network.updateAIConsent(change, admission: isCurrent)
            guard receipt.decision.enabled == change.enabled,
                  receipt.decision.revision >= change.expected_revision,
                  receipt.current.revision >= receipt.decision.revision,
                  !change.enabled || receipt.decision.notice_digest == change.notice_digest else {
                throw NetworkError.decodingError
            }
        } catch {
            if (error as? NetworkError)?.cardReadStatus == 409 {
                conflicted = true
            } else {
                self.error = "Change unconfirmed. Retry this change when connected."
                busy = false
                return
            }
        }
        busy = false
        guard isCurrent() else { return }
        if savedChange() == change { UserDefaults.standard.removeObject(forKey: pendingKey) }
        await refresh()
        if conflicted { error = "The decision or notice changed. Review it again." }
    }

    /// A refresh or a delayed confirmation cannot submit the previous input.
    func continueAction() async {
        guard !busy, let reviewed = choice, reviewed.allowsProcessing else { return }
        await refresh()
        guard let choice, choice.allowsProcessing, pendingChange == nil, isCurrent(),
              choice.state.revision == reviewed.state.revision,
              choice.notice.digest == reviewed.notice.digest else {
            error = "AI settings changed or couldn’t be checked. Review the current setting."
            return
        }
        finish(true)
    }

    func cancel() { finish(false) }

    private func finish(_ allowed: Bool) {
        let completion = action
        action = nil
        showing = false
        completion?(allowed && isCurrent())
    }
}

struct AIProcessingSettings: View {
    @StateObject private var flow = AIConsentFlow()

    var body: some View {
        AIProcessingForm(flow: flow, isSettings: true)
            .task { await flow.refresh() }
    }
}

extension View {
    func aiProcessingSheet(_ flow: AIConsentFlow) -> some View {
        sheet(isPresented: Binding(get: { flow.showing }, set: { if !$0 { flow.cancel() } })) {
            NavigationStack {
                AIProcessingForm(flow: flow, isSettings: false)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { flow.cancel() }
                                .accessibilityIdentifier("ai.cancel")
                        }
                    }
            }
        }
        .onDisappear { flow.cancel() }
    }
}

private struct AIProcessingForm: View {
    @ObservedObject var flow: AIConsentFlow
    let isSettings: Bool

    var body: some View {
        Form {
            if let choice = flow.choice {
                Section {
                    Text(status(choice))
                        .accessibilityIdentifier("ai.status")
                    if choice.notice.isComplete {
                        Text(choice.notice.title ?? "").font(.headline)
                        Text(choice.notice.summary ?? "")
                    } else {
                        Text("The current notice is unavailable. You can still edit, save and sync notes.")
                    }
                }
                if choice.notice.isComplete {
                    Section("Data used") {
                        ForEach(choice.notice.data_categories ?? [], id: \.self) { Text($0) }
                    }
                    Section("Services and fallbacks") {
                        ForEach(choice.notice.receivers ?? []) { receiver in
                            if let url = receiver.policyURL { Link(receiver.name, destination: url) }
                        }
                    }
                }
                Section {
                    Text("You can turn this off in Settings → AI processing. Requests already sent can’t be recalled. Work already in progress may finish while a change is pending.")
                    Text("Decision \(choice.state.revision) · Notice \(String((choice.notice.digest ?? "unavailable").prefix(12)))")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("ai.revision")
                }
            }
        }
        .navigationTitle("AI processing")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if let error = flow.error {
                    Text(error).font(.footnote).accessibilityIdentifier("ai.error")
                }
                if flow.busy {
                    ProgressView().frame(minHeight: 44)
                } else if let change = flow.pendingChange {
                    Text(change.enabled ? "Enabling AI is unconfirmed." : "Turning off AI is unconfirmed.")
                    Button("Retry change") { Task { await flow.retry() } }
                        .accessibilityIdentifier("ai.retry")
                } else if let choice = flow.choice {
                    if choice.allowsProcessing && !isSettings {
                        Button("Continue") { Task { await flow.continueAction() } }
                            .accessibilityIdentifier("ai.continue")
                    }
                    if !choice.allowsProcessing, choice.notice.isComplete, !choice.pending {
                        Button("Enable AI processing") { Task { await flow.choose(true) } }
                            .accessibilityIdentifier("ai.enable")
                    }
                    if choice.state.enabled && isSettings {
                        Button("Turn off AI processing", role: .destructive) { Task { await flow.choose(false) } }
                            .accessibilityIdentifier("ai.disable")
                    }
                    if choice.pending || !choice.notice.isComplete || isSettings {
                        checkAgain
                    }
                } else {
                    checkAgain
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding()
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
        }
    }

    private var checkAgain: some View {
        Button("Check again") { Task { await flow.refresh() } }
            .accessibilityIdentifier("ai.refresh")
    }

    private func status(_ choice: AIConsentChoice) -> String {
        if choice.pending { return "Waiting for confirmation" }
        if choice.allowsProcessing { return "AI processing is on" }
        if choice.state.enabled { return "Review the current notice to use AI" }
        return "AI processing is off"
    }
}
