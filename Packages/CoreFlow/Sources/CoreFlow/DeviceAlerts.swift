import Combine
import Foundation

@MainActor
public protocol DeviceAlertSystem {
    func authorized(prompt: Bool) async throws -> Bool
    func register()
    func stop()
}

@MainActor
public protocol DeviceAlertServing {
    func register(deviceToken: String) async throws -> String
    func remove(id: String) async throws
}

/// One installation can opt in for a single signed-in account at a time.
/// Only the preference and the revocation receipt survive a restart.
@MainActor
public final class DeviceAlerts: ObservableObject {
    public enum Phase: Equatable {
        case off, requesting, on, denied, retry, removalPending
    }

    @Published public private(set) var phase: Phase = .off
    private let system: any DeviceAlertSystem
    private let preferences: UserDefaults
    private let ownerKey = "chorai.alerts.owner"
    private let enabledKey = "chorai.alerts.enabled"
    private let receiptKey = "chorai.alerts.registration"
    private var owner: String?
    private var generation: UInt64?
    private var client: (any DeviceAlertServing)?
    private var revision = UUID()
    private var updates: Task<Void, Never>?

    public init(system: any DeviceAlertSystem, preferences: UserDefaults = .standard) {
        self.system = system
        self.preferences = preferences
    }

    public var wantsAlerts: Bool {
        phase == .requesting || owner.map { isEnabled(for: $0) } == true
    }

    public func isEnabled(for account: String) -> Bool {
        preferences.string(forKey: ownerKey) == account && preferences.bool(forKey: enabledKey)
    }

    /// Called only after the current session and its access have been verified.
    public func activate(owner account: String, generation: UInt64, client: any DeviceAlertServing) async {
        if let owner, owner != account || self.generation != generation {
            await deactivate()
            guard self.owner == nil else { return }
        }
        if let stored = preferences.string(forKey: ownerKey), stored != account {
            system.stop()
            forget()
        }
        owner = account
        self.generation = generation
        self.client = client
        if isEnabled(for: account) {
            await begin(prompt: false)
        } else if preferences.string(forKey: receiptKey) != nil {
            await disable(phase: .off)
        }
    }

    public func deactivate() async {
        let previous = client
        let receipt = preferences.string(forKey: receiptKey)
        if preferences.string(forKey: ownerKey) != nil || phase == .requesting { system.stop() }
        revision = UUID()
        owner = nil
        generation = nil
        client = nil
        phase = .off
        forget()
        if let receipt, let previous {
            await serialize { try? await previous.remove(id: receipt) }
        }
    }

    public func setEnabled(_ enabled: Bool) async {
        guard client != nil else { return }
        if enabled { await begin(prompt: true) }
        else { await disable(phase: .off) }
    }

    private func begin(prompt: Bool) async {
        guard let owner else { return }
        let request = UUID()
        revision = request
        phase = .requesting
        do {
            let allowed = try await system.authorized(prompt: prompt)
            guard revision == request else { return }
            guard allowed else {
                await disable(phase: .denied)
                return
            }
            preferences.set(owner, forKey: ownerKey)
            preferences.set(true, forKey: enabledKey)
            system.register()
        } catch {
            if revision == request { phase = .retry }
        }
    }

    public func registrationFailed() {
        if let owner, isEnabled(for: owner) { phase = .retry }
    }

    public func receive(token: Data) async {
        guard let owner, isEnabled(for: owner), let client else { return }
        guard !token.isEmpty, token.count <= 256 else { registrationFailed(); return }
        let request = revision
        let session = generation
        await serialize { [self] in
            guard request == revision, isEnabled(for: owner) else { return }
            do {
                let tokenString = token.map { String(format: "%02x", $0) }.joined()
                let id = try await client.register(deviceToken: tokenString)
                guard request == revision else {
                    // Opt-out or a different login can win while Go is committing.
                    do {
                        try await client.remove(id: id)
                    } catch {
                        guard self.owner == owner, generation == session, !isEnabled(for: owner) else { return }
                        preferences.set(owner, forKey: ownerKey)
                        preferences.set(id, forKey: receiptKey)
                        phase = .removalPending
                    }
                    return
                }
                preferences.set(id, forKey: receiptKey)
                phase = .on
            } catch {
                if request == revision { phase = .retry }
            }
        }
    }

    private func disable(phase next: Phase) async {
        revision = UUID()
        let request = revision
        system.stop()
        preferences.set(false, forKey: enabledKey)
        phase = next
        guard let client, let receipt = preferences.string(forKey: receiptKey) else {
            forget()
            return
        }
        await serialize { [self] in
            do {
                try await client.remove(id: receipt)
                if request == revision, preferences.string(forKey: receiptKey) == receipt { forget() }
            } catch {
                if request == revision { phase = .removalPending }
            }
        }
    }

    private func forget() {
        for key in [ownerKey, enabledKey, receiptKey] { preferences.removeObject(forKey: key) }
    }

    // Preserve APNs callback order even when the first network reply is slow.
    private func serialize(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = updates
        let next = Task {
            await previous?.value
            await operation()
        }
        updates = next
        await next.value
    }
}
