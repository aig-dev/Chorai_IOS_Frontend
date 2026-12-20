import CoreFlow
import SwiftUI
import UserNotifications

@MainActor
struct IOSAlertSystem: DeviceAlertSystem {
    let center = UNUserNotificationCenter.current()

    func authorized(prompt: Bool) async throws -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined where prompt:
            return try await center.requestAuthorization(options: [.alert, .sound])
        default:
            return false
        }
    }

    func register() { UIApplication.shared.registerForRemoteNotifications() }

    func stop() {
        UIApplication.shared.unregisterForRemoteNotifications()
        center.removeAllDeliveredNotifications()
    }
}

@MainActor
final class DeviceNotifications: NSObject, UIApplicationDelegate, ObservableObject, UNUserNotificationCenterDelegate {
    static let alerts: DeviceAlerts = {
        #if DEBUG
        if DeviceAlertFixture.active {
            return DeviceAlerts(system: DeviceAlertFixture.shared, preferences: DeviceAlertFixture.shared.preferences)
        }
        #endif
        return DeviceAlerts(system: IOSAlertSystem())
    }()
    @Published var requestedInbox: String?

    static var account: String? {
        #if DEBUG
        if DeviceAlertFixture.active { return DeviceAlertFixture.owner }
        #endif
        guard let scope = AuthManager.shared.currentNoteScope else { return nil }
        return scope.environmentID + "|" + scope.actorID
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        guard AuthManager.shared.canEnterProduct, let account = Self.account,
              Self.alerts.isEnabled(for: account) else { return }
        Task { await Self.alerts.receive(token: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Self.alerts.registrationFailed()
    }

    // Payloads never choose an actor, URL or content identifier. Loading the
    // inbox goes through the current session and the normal visibility checks.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              response.notification.request.trigger is UNPushNotificationTrigger else { return }
        await openInbox()
    }

    private func openInbox() {
        guard let account = Self.account, Self.alerts.isEnabled(for: account) else { return }
        requestedInbox = account
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        guard notification.request.trigger is UNPushNotificationTrigger else { return [] }
        return await MainActor.run {
            guard let account = Self.account, Self.alerts.isEnabled(for: account) else { return [] }
            #if DEBUG
            if DeviceAlertFixture.active {
                DeviceAlertFixture.shared.received = true
                return [.banner]
            }
            #endif
            return AuthManager.shared.canEnterProduct ? [.banner] : []
        }
    }
}

struct DeviceAlertLifecycle: ViewModifier {
    @ObservedObject var delegate: DeviceNotifications
    @ObservedObject private var auth = AuthManager.shared

    private struct Connection: Equatable {
        let generation: UInt64
        let phase: AuthSessionPhase
        let allowed: Bool
    }

    private var canOpenInbox: Bool {
        auth.canEnterProduct && !auth.needsInterestSelection && !auth.isRequestingDeletion
    }

    private var inbox: Binding<Bool> {
        Binding(get: {
            guard canOpenInbox, let account = DeviceNotifications.account else { return false }
            return delegate.requestedInbox == account && DeviceNotifications.alerts.isEnabled(for: account)
        }, set: { if !$0 { delegate.requestedInbox = nil } })
    }

    func body(content: Content) -> some View {
        content
            .task(id: Connection(generation: auth.sessionGeneration, phase: auth.sessionPhase, allowed: auth.canEnterProduct)) {
                await update()
            }
            .sheet(isPresented: inbox) {
                if canOpenInbox, let actor = auth.currentUser?.id {
                    NavigationStack {
                        NotificationView(actorID: actor)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Done") { delegate.requestedInbox = nil }
                                }
                            }
                    }
                    .id(actor)
                }
            }
    }

    private func update() async {
        guard !Task.isCancelled else { return }
        let alerts = DeviceNotifications.alerts
        if auth.canEnterProduct, let account = DeviceNotifications.account,
           let client = NetworkManager.shared.deviceAlertClient() {
            await alerts.activate(owner: account, generation: auth.sessionGeneration, client: client)
        } else if auth.sessionPhase == .signedOut || auth.sessionPhase == .needsLogin || auth.sessionPhase == .verified {
            delegate.requestedInbox = nil
            await alerts.deactivate()
        }
    }
}

struct DeviceAlertSetting: View {
    @ObservedObject private var alerts = DeviceNotifications.alerts
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: {
                alerts.wantsAlerts
            }, set: { value in
                Task { await alerts.setEnabled(value) }
            })) {
                HStack(spacing: 16) {
                    Image(systemName: "bell")
                        .resizable().scaledToFit().frame(width: 24, height: 24)
                    Text("Push notifications").font(.body.weight(.medium))
                }
                .foregroundStyle(ChoraiTheme.ink)
            }
            .frame(minHeight: 44)
            .tint(ChoraiTheme.accent)
            .accessibilityIdentifier("settings.device-alerts")
            switch alerts.phase {
            case .denied:
                Button("Allow notifications in iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("settings.device-alerts.system")
            case .retry:
                Button("Couldn’t connect. Try again") { Task { await alerts.setEnabled(true) } }
                    .buttonStyle(.borderless)
            case .removalPending:
                Text("Off here. We’ll retry disconnecting when you’re online.").foregroundStyle(ChoraiTheme.secondaryInk)
            case .requesting:
                Text("Connecting…").foregroundStyle(ChoraiTheme.secondaryInk)
            case .off, .on: EmptyView()
            }
        }
        .font(.footnote)
    }
}

#if DEBUG
/// Uses the simulator’s permission dialog only for a manual simctl rehearsal.
/// No fixture path calls Apple's token service or the production API.
@MainActor
final class DeviceAlertFixture: ObservableObject, DeviceAlertSystem, DeviceAlertServing {
    static let active = ProcessInfo.processInfo.arguments.contains("--ui-test-device-alerts")
    static let shared = DeviceAlertFixture()
    static let owner = "alert-fixture"
    let preferences = UserDefaults(suiteName: "alerts-fixture-" + UUID().uuidString)!
    private let mode = ProcessInfo.processInfo.environment["CHORAI_DEVICE_ALERT_TEST"]
    @Published var status = "waiting"
    @Published var received = false

    func authorized(prompt: Bool) async throws -> Bool {
        if mode == "simctl" { return try await IOSAlertSystem().authorized(prompt: prompt) }
        return mode != "denied"
    }
    func register() {
        Task { await DeviceNotifications.alerts.receive(token: Data([0, 21, 255])) }
    }
    func stop() {}
    func register(deviceToken: String) async throws -> String {
        guard deviceToken == "0015ff" else { throw URLError(.badServerResponse) }
        status = "registered"
        return "fixture-receipt"
    }
    func remove(id: String) async throws {
        guard id == "fixture-receipt" else { throw URLError(.badServerResponse) }
        status = "removed"
    }
}
#endif
