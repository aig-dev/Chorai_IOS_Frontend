import XCTest
import UIKit
import AVFAudio
import Speech
import CoreFlow
@testable import ArcNote

@MainActor
final class NotificationMappingTests: XCTestCase {
    private func notification(
        id: String = "ntf_1", source: String, type: String, target: String
    ) throws -> CommunityNotification {
        let data: [String: Any] = [
            "notification_id": id, "source_type": source,
            "payload_ref": "notification-event:v1:private-event", "display_text": "   ",
            "is_read": false, "created_at": "2026-12-27T01:00:00Z",
            "source_actor": ["actor_id": "act_1", "username": "Mira"],
            "target": ["type": type, "id": target]
        ]
        let payload: [String: Any] = [
            "success": true, "data": [data], "unread_count": 1,
            "meta": ["total": 1, "page": 1, "per_page": 20]
        ]
        let raw = try JSONSerialization.data(withJSONObject: payload)
        let response = try JSONDecoder().decode(NotificationInboxResponse.self, from: raw)
        let page = try NetworkNotificationService.map(response: response)
        return try XCTUnwrap(page.items.first)
    }

    func testOnlyMatchingTargetsCanNavigateAndNoInternalReferenceIsDisplayed() throws {
        let follow = try notification(source: "follow", type: "ACTOR", target: "act_1")
        XCTAssertEqual(follow.target, .actor("act_1"))
        XCTAssertEqual(follow.displayText, "New notification")
        XCTAssertEqual(try notification(source: "comment", type: "ASSET", target: "card.2").target, .asset("card.2"))
        for (source, type, id) in [
            ("follow", "ACTOR", "act_2"), ("follow", "ASSET", "card"),
            ("like", "ACTOR", "act_1"), ("comment", "ASSET", "../bad"),
            ("comment", "ASSET", "card "), ("like", "ASSET", String(repeating: "n", count: 65))
        ] {
            XCTAssertEqual(try notification(source: source, type: type, target: id).target, .legacy)
        }
    }

    func testInvalidNotificationIdentityCannotReachTheReadEndpoint() throws {
        XCTAssertThrowsError(try notification(id: "../a", source: "like", type: "ASSET", target: "card")) {
            XCTAssertEqual($0 as? NotificationInboxError, .contract(code: "invalid_notification_id"))
        }
    }
}

@MainActor
final class AuthNoteAccessTests: XCTestCase {
    func testAdministratorOpensScopedNotesOnlyWhileOnlineAndVerified() {
        let auth = AuthManager.shared
        let network = NetworkManager.shared
        let wasConnected = network.isConnected
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession(); network.isConnected = wasConnected }
        network.isConnected = true
        auth.saveUserSession(AuthResponse(success: true, message: nil, data: AuthResponseData(
            token: "test-online-administrator",
            user: User(id: "test-admin", username: "Test", email: "test@example.invalid",
                       avatar: nil, bio: nil, credit: 0, createdAt: "2026-11-20T00:00:00Z"),
            isNewUser: false,
            productAccess: AccessState(mode: "unavailable", status: "allowed", scope: nil,
                                       reasonCode: "admin_bypass"))))
        XCTAssertTrue(auth.canEnterProduct)
        XCTAssertTrue(auth.canOpenLocalNotes)
        XCTAssertFalse(auth.offlineNoteAccess.allows(auth.currentNoteScope))
        network.isConnected = false
        XCTAssertFalse(auth.canOpenLocalNotes)
        network.isConnected = true
        XCTAssertTrue(auth.canOpenLocalNotes)
        auth.markSessionNeedsLogin()
        XCTAssertFalse(auth.canEnterProduct)
        XCTAssertFalse(auth.canOpenLocalNotes)
        XCTAssertFalse(auth.isLoggedIn, "Online bypass must not retain an offline session after rejection")
    }

    func testRestrictedAccountLosesPriorGrantAndCannotSync() {
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        auth.saveUserSession(AuthResponse(success: true, message: nil, data: AuthResponseData(
            token: "test-ordinary",
            user: User(id: "test-ordinary", username: "Test", email: "",
                       avatar: nil, bio: nil, credit: 0, createdAt: "2026-11-20T00:00:00Z"),
            isNewUser: false,
            productAccess: AccessState(mode: "private_beta", status: "allowed", scope: "product_full", reasonCode: nil))))
        let scope = auth.currentNoteScope
        XCTAssertTrue(auth.offlineNoteAccess.allows(scope))
        auth.markAccountRestricted()
        XCTAssertEqual(auth.accessState?.reasonCode, "account_restricted")
        XCTAssertFalse(auth.offlineNoteAccess.allows(scope))
        XCTAssertFalse(auth.canOpenLocalNotes)
        XCTAssertFalse(auth.canEnterProduct)
        auth.loadUserSession()
        XCTAssertFalse(auth.offlineNoteAccess.allows(scope))
        XCTAssertFalse(auth.canEnterProduct)
    }
}

@MainActor
final class IsolatedInboxHandoffTests: XCTestCase {
    func testFirstPageCanMarkEveryVisibleNotificationAndReceiveWebUpdates() async throws {
        struct Fixture: Decodable {
            let origin, phone, password, account_id, asset_id, unread: String
        }
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_INBOX_FIXTURE"] else {
            throw XCTSkip("Requires a disposable local inbox")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.origin),
              url.host == "127.0.0.1", url.port != nil, fixture.account_id == "act_editor_owner",
              APIConfiguration.baseURL == fixture.origin else { return XCTFail("Expected isolated origin") }
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        _ = try await NetworkManager.firstValue(auth.login(identifier: fixture.phone, password: fixture.password))
        guard auth.canEnterProduct, auth.currentUser?.id == fixture.account_id else {
            return XCTFail("Expected the isolated inbox owner")
        }
        let store = NotificationInboxStore(service: NetworkNotificationService())
        store.load(actorID: fixture.account_id)
        let deadline = ContinuousClock.now + .seconds(25)
        while store.phase == .loading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(store.phase, .ready)
        XCTAssertTrue(store.hasMore)
        XCTAssertEqual(store.items.count, 20)
        XCTAssertEqual(store.unreadCount, Int(fixture.unread))
        XCTAssertEqual(store.items.first?.target, .asset(fixture.asset_id))
        if store.unreadCount > 0 {
            store.markAllRead()
            while store.isMarkingAll && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertEqual(store.unreadCount, 0)
        XCTAssertNil(store.actionFailure)
        XCTAssertTrue(store.items.allSatisfy(\.isRead))
    }
}

@MainActor
final class IsolatedAccountDeletionTests: XCTestCase {
    func testPrivateBetaSignupAndDeviceRegistrationAgainstIsolatedGo() async throws {
        struct Fixture: Decodable {
            let origin: String
            let email: String
            let password: String
            let verification: String
            let invitation: String
        }
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_SIGNUP_FIXTURE"] else {
            throw XCTSkip("Requires a disposable signup and local verification code")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.origin),
              url.host == "127.0.0.1", url.port != nil, APIConfiguration.baseURL == fixture.origin,
              fixture.email.hasSuffix("@example.invalid") else { return XCTFail("Expected isolated signup origin") }

        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        _ = try await NetworkManager.firstValue(auth.register(
            username: "native_qa", email: fixture.email, password: fixture.password,
            verificationCode: fixture.verification, accessCode: fixture.invitation,
            idempotencyKey: UUID().uuidString
        ))
        guard auth.canEnterProduct, auth.currentUser?.email == fixture.email else {
            return XCTFail("New account lacks private beta access")
        }
        // Capture must work before any device token is registered, including after declining AI.
        let scope = try XCTUnwrap(auth.currentNoteScope)
        struct Denied: DeviceAlertSystem {
            func authorized(prompt: Bool) async throws -> Bool { false }
            func register() { XCTFail("Denied permission cannot register a device") }
            func stop() {}
        }
        let suite = "first-note." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let alerts = DeviceAlerts(system: Denied(), preferences: preferences)
        let client = try XCTUnwrap(NetworkManager.shared.deviceAlertClient())
        await alerts.activate(owner: scope.actorID, generation: auth.sessionGeneration, client: client)
        await alerts.setEnabled(true)
        XCTAssertEqual(alerts.phase, .denied)
        let service = NetworkNoteSyncService(scope: scope)
        let initial = try await service.manifest()
        XCTAssertTrue(initial.complete && initial.notes.isEmpty)
        let consent = AIConsentFlow()
        await consent.refresh()
        await consent.choose(false)
        XCTAssertNil(consent.error)
        XCTAssertEqual(consent.choice?.allowsProcessing, false)
        XCTAssertEqual(consent.choice?.state.revision, 0)
        XCTAssertEqual(consent.choice?.state.enabled, false)
        XCTAssertTrue(try XCTUnwrap(consent.choice?.state.decision_id).hasPrefix("aic_"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let body = OfflineNoteBody(content: "My first private thought")
        let draft = try await local.create(body: body)
        let sync = try NoteSyncCoordinator(store: local, service: service)
        await sync.resume()
        await sync.synchronize(forceRetry: true)
        let saved = try await local.note(localID: draft.localID)
        XCTAssertEqual(saved?.isSynchronized, true)
        XCTAssertEqual(saved?.isPublic, false)
        await sync.suspend()
        try await local.close()
        let remote = try await service.detail(assetID: XCTUnwrap(saved?.serverAssetID))
        XCTAssertEqual(remote.body.content.trimmingCharacters(in: .whitespacesAndNewlines), body.content)
        let reopened = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let restored = try await reopened.note(localID: draft.localID)
        XCTAssertEqual(restored?.body.content.trimmingCharacters(in: .whitespacesAndNewlines), body.content)
        try await reopened.close()
        XCTAssertEqual(ChoraiWebDestination.report.absoluteString, "https://chorai.app/report")

        await alerts.deactivate()
        let first = try await client.register(deviceToken: String(repeating: "01", count: 32))
        let repeated = try await client.register(deviceToken: String(repeating: "01", count: 32))
        XCTAssertTrue(first == repeated)
        let second = try await client.register(deviceToken: String(repeating: "02", count: 32))
        XCTAssertTrue(first != second)
        try await client.remove(id: first)
        try await client.remove(id: second)
        _ = try await NetworkManager.firstValue(auth.logoutCurrentSession())
        XCTAssertFalse(auth.isAuthenticated)
    }

    // Opt-in only. Accept a specific loopback server and synthetic account.
    // Do not send fixture credentials through XCUIElement.typeText, which logs input.
    func testPhoneDeletionAndRecoveryAgainstIsolatedGo() async throws {
        struct Fixture: Decodable {
            let origin: String
            let account_id: String
            let phone: String
            let password: String
        }
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_DELETION_FIXTURE"] else {
            throw XCTSkip("Requires an isolated Go server and disposable phone fixture")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.origin),
              url.host == "127.0.0.1", url.port != nil, !fixture.account_id.isEmpty,
              APIConfiguration.baseURL == fixture.origin else { return XCTFail("Expected isolated fixture origin") }

        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        _ = try await NetworkManager.firstValue(auth.login(identifier: fixture.phone, password: fixture.password))
        guard auth.currentUser?.id == fixture.account_id, auth.canEnterProduct else {
            return XCTFail("Wrong synthetic account or missing ordinary access")
        }

        let request = AccountDeletionFlow(intent: .request)
        await request.verify(.phone(fixture.phone, fixture.password))
        guard request.step == .review else { return XCTFail("Expected independent reauthentication") }
        await request.confirm()
        guard case let .pending(deadline) = auth.deletionNotice else { return XCTFail("Missing pending receipt") }
        XCTAssertFalse(auth.isLoggedIn)
        auth.loadUserSession()
        XCTAssertFalse(auth.canOpenLocalNotes)
        XCTAssertFalse(auth.isAuthenticated)
        do {
            _ = try await NetworkManager.firstValue(auth.login(identifier: fixture.phone, password: fixture.password))
            XCTFail("Ordinary login must not restore this account")
        } catch NetworkError.api(403, "ACCOUNT_DELETION_PENDING", _, _) {}

        let recovery = AccountDeletionFlow(intent: .status)
        await recovery.verify(.phone(fixture.phone, fixture.password))
        XCTAssertEqual(recovery.step, .pending(deadline))
        XCTAssertFalse(auth.isAuthenticated)
        await recovery.confirm()
        XCTAssertEqual(recovery.step, .restored)
        XCTAssertFalse(auth.isAuthenticated)
        _ = try await NetworkManager.firstValue(auth.login(identifier: fixture.phone, password: fixture.password))
        XCTAssertEqual(auth.currentUser?.id, fixture.account_id)
        XCTAssertTrue(auth.canEnterProduct)
        _ = try await NetworkManager.firstValue(auth.logoutCurrentSession())
    }
}

@MainActor
final class IsolatedCaptureHandoffTests: XCTestCase {
    func testPrivateSharedTextIsSyncedOnce() async throws {
        struct Fixture: Decodable { let origin, phone, password, account_id: String }
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_CAPTURE_FIXTURE"] else {
            throw XCTSkip("Requires a disposable local owner")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.origin),
              url.host == "127.0.0.1", url.port != nil, fixture.account_id == "act_editor_owner",
              APIConfiguration.baseURL == fixture.origin else { return XCTFail("Expected isolated origin") }
        let phase = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_CAPTURE_PHASE"]
        guard phase == "capture-queued" || phase == "capture" else { return XCTFail("Missing capture phase") }
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        let local = LocalNotesController.shared
        // Exercise the ordinary activation observer. A receipt in the extension's App Group
        // is deliberately not a cloud write until the owner returns to the host application.
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await local.refreshAccess().value
        _ = try await NetworkManager.firstValue(auth.login(identifier: fixture.phone, password: fixture.password))
        guard auth.canEnterProduct, auth.currentUser?.id == fixture.account_id else {
            return XCTFail("Expected the isolated owner")
        }
        await local.refreshAccess().value
        let inbox = try XCTUnwrap(SharedCaptureInbox.appGroup())
        let active = try await inbox.current()
        let session = try XCTUnwrap(active)
        let scope = try XCTUnwrap(auth.currentNoteScope)
        if phase == "capture-queued" {
            var item = SharedCapture.received(text: "阅读原文", url: "https://example.org/essay?token=remove&chapter=2")
            item.thought = "周五提案，开场用这段"
            try await inbox.enqueue(item, for: session)
            await local.refreshAccess().value
            let queued = try await inbox.pending(actorID: scope.actorID, environment: scope.environmentID)
            XCTAssertEqual(queued.map(\.id), [item.id])
            XCTAssertFalse(local.library.notes.contains { $0.localID == item.id.uuidString })
            // End the temporary client on the server too. Leaving it active could evict
            // the independent Web session before its next read.
            _ = try await NetworkManager.firstValue(auth.logoutCurrentSession())
            await local.refreshAccess().value
            let signedOut = try await inbox.current()
            XCTAssertNil(signedOut)
            return
        }

        let queued = try await inbox.pending(actorID: scope.actorID, environment: scope.environmentID)
        XCTAssertEqual(queued.count, 1)
        let item = try XCTUnwrap(queued.first)
        do {
            _ = try await inbox.pending(actorID: "act_editor_other", environment: scope.environmentID)
            XCTFail("Another account could read a capture")
        } catch SharedCaptureError.sessionChanged {}
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await local.refreshAccess().value
        await local.library.synchronize(forceRetry: true)
        // Replay the same delivery after the local commit and activate a second time.
        try await inbox.enqueue(item, for: session)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await local.refreshAccess().value
        await local.library.synchronize(forceRetry: true)
        let remaining = try await inbox.pending(actorID: scope.actorID, environment: scope.environmentID)
        XCTAssertTrue(remaining.isEmpty)
        let deadline = ContinuousClock.now + .seconds(20)
        while local.library.notes.first(where: { $0.localID == item.id.uuidString })?.isSynchronized != true,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(80)) }
        let note = try XCTUnwrap(local.library.notes.first { $0.localID == item.id.uuidString })
        XCTAssertFalse(note.isPublic)
        XCTAssertTrue(note.isSynchronized)
        XCTAssertNotNil(note.serverAssetID)
        XCTAssertEqual(note.body.content, item.plainText)
        XCTAssertEqual(local.library.notes.filter { $0.localID == item.id.uuidString }.count, 1)
        try await sendOfflineVoiceDraft(scope: scope)
        _ = try await NetworkManager.firstValue(auth.logoutCurrentSession())
        await local.refreshAccess().value
        let cleared = try await inbox.current()
        XCTAssertNil(cleared)
    }

    private func sendOfflineVoiceDraft(scope: NoteStoreScope) async throws {
        let input = VoiceNoteSession(source: FixtureVoiceSource("voice-normal"),
                                     authorized: { AuthManager.shared.currentNoteScope == scope })
        await input.start()
        await input.stop()
        let body = OfflineNoteBody(content: try XCTUnwrap(input.takeText()))
        await input.stop()
        XCTAssertNil(input.takeText())

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let offline = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let note = try await offline.create(body: body)
        try await offline.close()
        let reopened = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let restored = try await reopened.note(localID: note.localID)
        XCTAssertEqual(restored?.body, body)
        let service = NetworkNoteSyncService(scope: scope)
        let sync = try NoteSyncCoordinator(store: reopened, service: service)
        await sync.resume()
        await sync.synchronize(forceRetry: true)
        await sync.synchronize(forceRetry: true)
        let saved = try await reopened.note(localID: note.localID)
        XCTAssertEqual(saved?.isPublic, false)
        XCTAssertEqual(saved?.isSynchronized, true)
        await sync.suspend()
        try await reopened.close()
    }
}

@MainActor
final class VoicePCMTests: XCTestCase {
    func testConvertsStereoBuffersToTranscriberFormatWithoutFiles() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Requires SpeechAnalyzer") }
        let hardware = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let speech = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                channels: 1, interleaved: false))
        let converter = try VoicePCMConverter(input: hardware, output: speech)
        var frames = 0
        for _ in 0..<10 {
            let raw = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: hardware, frameCapacity: 2048))
            raw.frameLength = 2048
            for channel in 0..<2 {
                for sample in 0..<2048 { raw.floatChannelData?[channel][sample] = 0.05 }
            }
            let converted = try await converter.convert(AnalyzerInput(buffer: raw))
            XCTAssertEqual(converted.buffer.format, speech)
            frames += Int(converted.buffer.frameLength)
            XCTAssertGreaterThan(abs(Int(converted.buffer.int16ChannelData?[0][100] ?? 0)), 10)
        }
        XCTAssertEqual(Double(frames), 20480.0 / 3.0, accuracy: 4.0)
    }
}

@MainActor
final class IsolatedLibraryHandoffTests: XCTestCase {
    func testOwnedSearchMatchesAllWebPagesAndClearsAfterSessionLoss() async throws {
        struct Fixture: Decodable { let origin, phone, password, account_id, asset_id: String }
        struct Web: Decodable { let ids: [String] }
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_LIBRARY_FIXTURE"] else {
            throw XCTSkip("Requires a disposable local library")
        }
        let file = URL(fileURLWithPath: path)
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        let expected = try JSONDecoder().decode(Web.self, from: Data(contentsOf:
            file.deletingLastPathComponent().appendingPathComponent("library-web.json")))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.origin),
              url.host == "127.0.0.1", url.port != nil, fixture.account_id == "act_editor_owner",
              APIConfiguration.baseURL == fixture.origin else { return XCTFail("Expected isolated origin") }
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        _ = try await NetworkManager.firstValue(auth.login(identifier: fixture.phone, password: fixture.password))
        guard auth.canEnterProduct, auth.currentUser?.id == fixture.account_id else {
            return XCTFail("Expected the isolated owner")
        }
        let manager = LibrarySearchManager()
        func finish() async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while manager.isLoading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(manager.isLoading)
            if manager.error != nil { XCTFail("Owned search failed") }
        }
        manager.search(query: "双端核验", scope: .notes, sort: .latestEdited)
        try await finish()
        XCTAssertEqual(manager.total, 205)
        for count in [100, 200] {
            XCTAssertEqual(manager.results.count, count)
            let last = try XCTUnwrap(manager.results.last?.id)
            manager.loadMore(ifLast: last)
            manager.loadMore(ifLast: last)
            try await finish()
        }
        XCTAssertEqual(manager.results.map(\.id), expected.ids)
        XCTAssertEqual(manager.results.first?.card.isPinned, true)
        XCTAssertEqual(manager.results.first?.card.rate, 5)
        manager.applySort(.rarityLowHigh)
        try await finish()
        XCTAssertEqual(manager.results.first?.id, fixture.asset_id)
        manager.search(query: "双端核验", scope: .notes, sort: .latestEdited)
        manager.search(query: "hidden.example", scope: .notes, sort: .latestEdited)
        try await finish()
        XCTAssertEqual(manager.results.map(\.id), [fixture.asset_id])
        for term in ["双端核验%", "双端核验_"] {
            manager.search(query: term, scope: .notes, sort: .latestEdited)
            try await finish()
            XCTAssertTrue(manager.results.isEmpty)
        }
        manager.search(query: "双端核验", scope: .notes, sort: .latestEdited)
        _ = try await NetworkManager.firstValue(auth.logoutCurrentSession())
        manager.search(query: "双端核验", scope: .notes, sort: .latestEdited)
        XCTAssertTrue(manager.results.isEmpty)
        XCTAssertNotNil(manager.error)
    }
}

@MainActor
final class ConnectedAppsTests: XCTestCase {
    func testPermissionsDistinguishPausedFeaturesAndIgnoreUnknownScopes() throws {
        let app = try JSONDecoder().decode(ConnectedApp.self, from: Data(
            #"{"id":"id","name":"Desk","scope":"notes:create notes:read:selected-extra","read_enabled":true}"#.utf8))
        XCTAssertTrue(app.canCreate)
        XCTAssertFalse(app.selectedRead)
        XCTAssertFalse(ConnectedAppsPage(enabled: false, apps: []).visible)
        XCTAssertTrue(ConnectedAppsPage(enabled: false, apps: [app]).visible)
        XCTAssertEqual(app.permissions(enabled: false), ["Creation paused"])
        XCTAssertEqual(app.permissions(enabled: true), ["Create private notes"])
    }

    func testWithdrawalFailureKeepsScopeButVerificationFailureHidesOldLabels() async {
        let session = AppGrantSession(actorID: "owner", generation: 1)
        let grant = ConnectedApp(id: UUID().uuidString, name: "Desk", scope: "notes:read:selected",
                                 read_enabled: false, selected_notes: [.init(note_id: "first", label: "Private")])
        XCTAssertEqual(grant.permissions(enabled: true), ["Reading paused"])
        var writes = 0
        let store = ConnectedAppsStore(session: { session }, list: { _ in
            if writes == 2 { throw NetworkError.noData }
            return ConnectedAppsPage(enabled: true, apps: [grant])
        }, change: { _, _, _ in
            writes += 1
            if writes == 1 { throw NetworkError.noData }
        })
        await store.load()
        await store.change(grant, noteID: "not-selected")
        XCTAssertEqual(writes, 0)
        await store.change(grant, noteID: "first")
        XCTAssertNotNil(store.failure)
        XCTAssertEqual(store.page?.apps.first?.name, "Desk")
        await store.change(grant)
        XCTAssertEqual(writes, 2)
        XCTAssertNil(store.page)
        XCTAssertNotNil(store.failure)
    }

    func testRetiredAccountCannotPublishNamesOrRevokeReplacement() async {
        let grant = ConnectedApp(id: UUID().uuidString, name: "Desk", scope: "notes:create",
                                 read_enabled: nil, selected_notes: nil)
        var session: AppGrantSession? = AppGrantSession(actorID: "owner", generation: 2)
        let other = AppGrantSession(actorID: "other", generation: 3)
        let store = ConnectedAppsStore(session: { session }, list: { _ in
            session = other
            return ConnectedAppsPage(enabled: true, apps: [grant])
        }, change: { _, _, _ in XCTFail("Previous session issued a mutation") })
        await store.load()
        XCTAssertNil(store.page)
        await store.change(grant)
        XCTAssertNil(store.failure)
    }
}

@MainActor
final class IsolatedConnectedAppsTests: XCTestCase {
    func testWithdrawOnPhoneAndChangeAccount() async throws {
        struct Fixture: Decodable { let origin, password, remove, keep: String }
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_APPS_FIXTURE"] else {
            throw XCTSkip("Requires the loopback MCP fixture")
        }
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: f.origin), url.host == "127.0.0.1",
              url.port != nil, APIConfiguration.baseURL == f.origin else {
            return XCTFail("Expected isolated MCP origin")
        }
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        _ = try await NetworkManager.firstValue(auth.login(identifier: "owner@example.invalid", password: f.password))
        guard auth.canEnterProduct, auth.currentUser?.id == "act_editor_owner" else { return XCTFail("Fixture login") }
        let session = try XCTUnwrap(AppGrantSession.current)
        let store = ConnectedAppsStore()
        await store.load()
        let apps = try XCTUnwrap(store.page?.apps)
        XCTAssertEqual(apps.count, 2)
        let reader = try XCTUnwrap(apps.first { $0.name == "Selected" && $0.selectedRead && !$0.canCreate })
        let writer = try XCTUnwrap(apps.first { $0.name == "Writer" && !$0.selectedRead && $0.canCreate })
        XCTAssertEqual(reader.read_enabled, true)
        XCTAssertEqual(Set(reader.selected_notes?.map(\.id) ?? []), [f.remove, f.keep])
        await store.change(reader, noteID: f.remove)
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.page?.apps.first(where: { $0.id == reader.id })?.selected_notes?.map(\.id), [f.keep])
        await store.change(writer)
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.page?.apps.map(\.id), [reader.id])
        auth.invalidateLocalSession()
        _ = try await NetworkManager.firstValue(auth.login(identifier: "other@example.invalid", password: f.password))
        XCTAssertEqual(auth.currentUser?.id, "act_editor_other")
        await store.load()
        XCTAssertEqual(store.page?.apps, [])
        do {
            _ = try await session.list()
            XCTFail("Retired session")
        } catch NetworkError.unauthorized {}
        await store.change(reader)
        XCTAssertEqual(store.page?.apps, [])
    }
}
