import XCTest
import AVFAudio
import Speech
import CoreFlow
@testable import ArcNote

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
        let client = try XCTUnwrap(NetworkManager.shared.deviceAlertClient())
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
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        _ = try await NetworkManager.firstValue(auth.login(identifier: fixture.phone, password: fixture.password))
        guard auth.canEnterProduct, auth.currentUser?.id == fixture.account_id else {
            return XCTFail("Expected the isolated owner")
        }
        let local = LocalNotesController.shared
        await local.refreshAccess().value
        let inbox = try XCTUnwrap(SharedCaptureInbox.appGroup())
        let active = try await inbox.current()
        let session = try XCTUnwrap(active)
        var item = SharedCapture.received(text: "阅读原文", url: "https://example.org/essay?token=remove&chapter=2")
        item.thought = "周五提案，开场用这段"
        for _ in 0..<2 {
            try await inbox.enqueue(item, for: session)
            await local.refreshAccess().value
            await local.library.synchronize(forceRetry: true)
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while local.library.notes.first(where: { $0.localID == item.id.uuidString })?.isSynchronized != true,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(80)) }
        let note = try XCTUnwrap(local.library.notes.first { $0.localID == item.id.uuidString })
        XCTAssertFalse(note.isPublic)
        XCTAssertTrue(note.isSynchronized)
        XCTAssertNotNil(note.serverAssetID)
        XCTAssertEqual(note.body.content, item.plainText)
        try await sendOfflineVoiceDraft(scope: XCTUnwrap(auth.currentNoteScope))
        auth.invalidateLocalSession()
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
