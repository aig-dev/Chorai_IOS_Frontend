import Alamofire
import Combine
import CoreFlow
import SwiftUI

struct ConnectedApp: Codable, Sendable, Identifiable, Equatable {
    struct Selection: Codable, Sendable, Identifiable, Equatable {
        let note_id: String
        let label: String
        var id: String { note_id }
    }

    let id: String
    let name: String
    let scope: String
    let read_enabled: Bool?
    var selected_notes: [Selection]?

    var canCreate: Bool { scope.split(separator: " ").contains("notes:create") }
    var selectedRead: Bool { scope.split(separator: " ").contains("notes:read:selected") }

    func permissions(enabled: Bool) -> [String] {
        var details = [String]()
        if canCreate { details.append(enabled ? "Create private notes" : "Creation paused") }
        if selectedRead { details.append(enabled && read_enabled == true ? "Read selected notes" : "Reading paused") }
        return details
    }
}

struct ConnectedAppsPage: Codable, Sendable {
    let enabled: Bool
    var apps: [ConnectedApp]
    var visible: Bool { enabled || !apps.isEmpty }
}

// Withdrawing an authorization remains available after product access expires.
// Only a signed-in account can manage grants. Never pass login details to a web view.
struct AppGrantSession: Equatable, Sendable {
    let actorID: String
    let generation: UInt64

    @MainActor static var current: Self? {
        let auth = AuthManager.shared
        guard auth.isAuthenticated, auth.sessionPhase == .verified,
              let id = auth.currentUser?.id, !id.isEmpty else { return nil }
        return Self(actorID: id, generation: auth.sessionGeneration)
    }

    @MainActor func list() async throws -> ConnectedAppsPage {
        let response = try await NetworkManager.firstValue(NetworkManager.shared.request(
            endpoint: APIEnvironment.connectedAppsPath, headers: ["X-Actor-ID": actorID],
            responseType: NetworkResponse<ConnectedAppsPage>.self, presentsError: false,
            suppressesPayloadLogging: true, admission: { self == Self.current }
        ))
        guard self == Self.current, response?.success == true, let page = response?.data else {
            throw NetworkError.noData
        }
        return page
    }

    @MainActor func withdraw(_ grant: String, noteID: String?) async throws {
        guard let path = APIEnvironment.changeGrantPath(grant, removingNote: noteID != nil),
              noteID.map({ !$0.isEmpty && $0.utf8.count <= 64 }) ?? true else {
            throw NetworkError.invalidURL
        }
        var origin = APIConfiguration.configuredEnvironment.webOrigin.absoluteString
        #if DEBUG && targetEnvironment(simulator)
        if APIConfiguration.environmentLabel == "override", URL(string: APIConfiguration.baseURL)?.host == "127.0.0.1" {
            origin = APIConfiguration.baseURL
        }
        #endif
        let response = try await NetworkManager.firstValue(NetworkManager.shared.request(
            endpoint: path, method: .post, parameters: noteID.map { ["note_id": $0] },
            headers: ["X-Actor-ID": actorID, "Origin": origin],
            responseType: NetworkResponse<EmptyResponseData>.self, presentsError: false,
            suppressesPayloadLogging: true, admission: { self == Self.current }
        ))
        guard self == Self.current, response?.success == true else { throw NetworkError.noData }
    }
}

@MainActor
final class ConnectedAppsStore: ObservableObject {
    @Published private(set) var page: ConnectedAppsPage?
    @Published private(set) var busy = false
    @Published private(set) var failure: String?
    private let session: @MainActor () -> AppGrantSession?
    private let list: @MainActor (AppGrantSession) async throws -> ConnectedAppsPage
    private let withdraw: @MainActor (AppGrantSession, String, String?) async throws -> Void
    private var owner: AppGrantSession?
    private var revision = 0

    init(
        session: @escaping @MainActor () -> AppGrantSession? = { .current },
        list: @escaping @MainActor (AppGrantSession) async throws -> ConnectedAppsPage = { try await $0.list() },
        change: @escaping @MainActor (AppGrantSession, String, String?) async throws -> Void = {
            try await $0.withdraw($1, noteID: $2)
        }
    ) {
        self.session = session
        self.list = list
        self.withdraw = change
    }

    var activeSession: AppGrantSession? { session() }

    func clear() {
        revision += 1
        page = nil
        failure = nil
        owner = nil
        busy = false
    }

    func load() async {
        clear()
        guard let user = session() else { return }
        owner = user
        let request = revision
        do {
            let latest = try await list(user)
            guard request == revision, session() == user, !Task.isCancelled else { return }
            page = latest
        } catch {
            guard request == revision, session() == user, !Task.isCancelled else { return }
            failure = "Couldn’t load connected apps."
        }
    }

    func change(_ app: ConnectedApp, noteID: String? = nil) async {
        guard let user = owner, user == session(), !busy, page?.apps.contains(app) == true else { return }
        if let noteID {
            guard app.selectedRead, app.selected_notes?.contains(where: { $0.id == noteID }) == true else { return }
        }
        let request = revision
        busy = true
        failure = nil
        defer { if request == revision { busy = false } }
        do {
            try await withdraw(user, app.id, noteID)
            // A new authorization may already exist. Reload, never revoke a replacement.
            if session() == user, owner == user { await load() }
        } catch {
            guard owner == user, session() == user, request == revision else { return }
            failure = "Couldn’t confirm this change. Review the connection and try again."
        }
    }

    static func settings() -> ConnectedAppsStore {
        #if DEBUG
        if LocalDevelopmentPreview.isEnabled {
            guard ProcessInfo.processInfo.arguments.contains("--ui-test-app-grants") else {
                return ConnectedAppsStore(session: { nil })
            }
            let sample = ConnectedApp(id: UUID().uuidString, name: "Sample reader", scope: "notes:read:selected",
                                      read_enabled: true, selected_notes: [
                                        .init(note_id: "first", label: "Interview plan"),
                                        .init(note_id: "second", label: "Reading list")
                                      ])
            var page = ConnectedAppsPage(enabled: true, apps: [sample])
            return ConnectedAppsStore(session: { .init(actorID: LocalPreviewFixtures.actorID, generation: 1) },
                                      list: { _ in page }, change: { _, _, id in
                if let id { page.apps[0].selected_notes?.removeAll { $0.id == id } }
                else { page.apps.removeAll() }
            })
        }
        #endif
        return ConnectedAppsStore()
    }
}

struct ConnectedAppsSection: View {
    @ObservedObject var store: ConnectedAppsStore
    @State private var confirming: ConnectedApp?

    var body: some View {
        Group {
            if store.page?.visible == true || store.failure != nil {
                SettingsFormSection(title: "Connected apps", identifier: "account-privacy.connected-apps") {
                    Text("App access is separate from AI processing. Disconnect an app here to stop its access.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let page = store.page {
                        if page.apps.isEmpty {
                            Text("No apps connected.").accessibilityIdentifier("apps.empty")
                        }
                        ForEach(page.apps) { app in
                            grant(app, enabled: page.enabled)
                        }
                    }
                    if let message = store.failure {
                        HStack {
                            Text(message).font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                            Button("Retry") { Task { await store.load() } }.frame(minHeight: 44)
                        }
                    }
                }
            }
        }
        .onChange(of: store.page == nil) { empty in
            if empty { confirming = nil }
        }
        .alert(item: $confirming) { app in
            Alert(title: Text("Disconnect \(app.name)?"),
                  message: Text("This stops future access. Copies the app already saved may remain."),
                  primaryButton: .destructive(Text("Disconnect")) { Task { await store.change(app) } },
                  secondaryButton: .cancel())
        }
    }

    private func grant(_ app: ConnectedApp, enabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(app.name).fontWeight(.medium)
            ForEach(app.permissions(enabled: enabled), id: \.self) { permission in
                Text(permission).font(.footnote).foregroundStyle(.secondary)
            }
            if app.selectedRead {
                Text("Access includes future edits. Removing access won’t delete copies already received.")
                    .font(.footnote).foregroundStyle(.secondary)
                if app.selected_notes?.isEmpty != false {
                    Text("No notes selected").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(app.selected_notes ?? []) { note in
                    HStack {
                        Text(note.label.isEmpty ? "Unavailable note" : note.label).lineLimit(2)
                        Spacer()
                        Button("Remove") { Task { await store.change(app, noteID: note.id) } }
                            .frame(minHeight: 44)
                            .accessibilityLabel("Remove \(note.label)")
                            .accessibilityIdentifier("apps.remove.\(note.id)")
                    }
                }
            }
            Button("Disconnect", role: .destructive) { confirming = app }
                .frame(minHeight: 44)
                .accessibilityIdentifier("apps.disconnect")
        }
        .buttonStyle(.borderless)
        .disabled(store.busy)
    }
}
