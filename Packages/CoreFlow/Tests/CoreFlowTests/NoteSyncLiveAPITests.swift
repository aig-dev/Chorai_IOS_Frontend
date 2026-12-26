import Foundation
import XCTest
@testable import CoreFlow

/// Opt-in: uses the actual local API and an ordinary authenticated QA account.
/// Tokens remain in the caller-owned file, outside test output and the repo.
final class NoteSyncLiveAPITests: XCTestCase {
    private func unwrap<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    private func fixture(root: URL? = nil) async throws -> (NoteLocalStore, M1LiveTransport) {
        guard let path = ProcessInfo.processInfo.environment["CHORAI_M1_SESSION_FILE"] else {
            throw XCTSkip("Local M1 API session was not supplied")
        }
        let object = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        let login = try unwrap(object["login"] as? [String: Any])
        let data = try unwrap(login["data"] as? [String: Any])
        let user = try unwrap(data["user"] as? [String: Any])
        let token = try unwrap(data["token"] as? String)
        let actor = try unwrap(user["id"] as? String)
        let endpoint = try unwrap(object["api_base_url"] as? String)
        guard let host = URL(string: endpoint)?.host, ["127.0.0.1", "localhost"].contains(host) else { throw XCTSkip("Live API fixture must be loopback") }
        let scope = NoteStoreScope(actorID: actor, environmentID: endpoint)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chorai-m1-20261105/live-client-tests").appendingPathComponent(UUID().uuidString)
        return (try await NoteLocalStore.open(rootURL: root ?? directory, scope: scope), M1LiveTransport(scope: scope, token: token))
    }

    func testCrossDeviceConflict() async throws {
        guard let step = ProcessInfo.processInfo.environment["CHORAI_CONFLICT_STEP"],
              let session = ProcessInfo.processInfo.environment["CHORAI_M1_SESSION_FILE"],
              ["draft", "resolve"].contains(step) else { throw XCTSkip("Requires Web handoff") }
        struct Baseline: Decodable { let id, a, second, b: String }
        let dir = URL(fileURLWithPath: session).deletingLastPathComponent()
        let root = dir.appendingPathComponent("offline")
        let base = try JSONDecoder().decode(Baseline.self, from: Data(contentsOf: dir.appendingPathComponent("simultaneous.json")))
        let (store, service) = try await fixture(root: root)
        let sync = try NoteSyncCoordinator(store: store, service: service)
        if step == "draft" {
            for (id, token) in [(base.id, base.a), (base.second, base.b)] {
                let snapshot = try await service.detail(assetID: id)
                XCTAssertEqual(token, snapshot.syncToken)
                _ = try await store.applyRemote(snapshot, localID: nil, expectedGeneration: nil)
            }
            let b = try unwrap(try await store.note(serverAssetID: base.second))
            _ = try await store.saveBody(localID: b.localID, body: .init(content: "Mobile winner"))
            await sync.resume()
            await sync.synchronize(forceRetry: true)
            await sync.suspend()
            let a = try unwrap(try await store.note(serverAssetID: base.id))
            _ = try await store.saveBody(localID: a.localID, body: .init(content: "Late mobile draft"))
            try await store.close()
            return
        }
        let saved = try unwrap(try await store.note(serverAssetID: base.id))
        XCTAssertEqual(saved.body.content, "Late mobile draft")
        XCTAssertEqual(saved.baseSyncToken, base.a)
        await sync.resume()
        await sync.synchronize(forceRetry: true)
        await sync.suspend()
        try await store.close()
        let reopened = try await NoteLocalStore.open(rootURL: root, scope: service.scope)
        let both = try unwrap(try await reopened.note(serverAssetID: base.id))
        XCTAssertEqual(both.syncIssue, "conflict")
        XCTAssertEqual(both.body.content, "Late mobile draft")
        XCTAssertEqual(both.remoteSnapshot?.body.content.trimmingCharacters(in: .whitespacesAndNewlines), "Web winner")
        let retry = try NoteSyncCoordinator(store: reopened, service: service)
        await retry.resume()
        let copy = try await retry.saveLocalAsNewNote(localID: both.localID)
        await retry.synchronize(forceRetry: true)
        await retry.synchronize(forceRetry: true)
        await retry.suspend()
        let retained = try unwrap(try await reopened.note(localID: copy.localID))
        XCTAssertTrue(retained.isSynchronized)
        XCTAssertFalse(retained.isPublic)
        XCTAssertNotEqual(retained.serverAssetID, base.id)
        try await reopened.close()
    }

    func testLiveCommittedResponseLossReopensAndReplaysOneVersion() async throws {
        let (store, service) = try await fixture()
        let note = try await store.create(body: OfflineNoteBody(content: "M1 live lost ACK " + UUID().uuidString))
        await service.loseNextAcknowledgment()
        let sync = try NoteSyncCoordinator(store: store, service: service)
        await sync.resume(); await sync.synchronize(); await sync.suspend()
        let pending = try unwrap(try await store.note(localID: note.localID)?.pendingOperation)
        let root = store.directoryURL.deletingLastPathComponent()
        try await store.close()
        let reopened = try await NoteLocalStore.open(rootURL: root, scope: service.scope)
        let saved = try await observeScheduledRetry(store: reopened, service: service, localID: note.localID)
        XCTAssertTrue(saved.isSynchronized)
        let requests = await service.operations
        guard requests.count == 2 else { return XCTFail("Expected one original and one scheduled attempt") }
        XCTAssertEqual(requests[0].operationID, pending.operationID)
        XCTAssertEqual(requests[0].requestBody, pending.requestBody)
        XCTAssertEqual(requests[0].operationID, requests[1].operationID)
        XCTAssertEqual(requests[0].requestBody, requests[1].requestBody)
        let replies = await service.receipts
        guard replies.count == 2 else { return XCTFail("Expected two matching receipts") }
        XCTAssertEqual(replies[0], replies[1])
        XCTAssertEqual(pending.reservedCreateID(actorID: service.scope.actorID), replies[0].assetID)
        let remote = try await service.detail(assetID: try unwrap(saved.serverAssetID))
        XCTAssertEqual(remote.body.content.trimmingCharacters(in: .whitespacesAndNewlines), note.body.content)
        try await reopened.close()
    }

    func testLiveDroppedCreateResponseWithTwoLaterWritersRetainsBothVersions() async throws {
        let (store, service) = try await fixture()
        let note = try await store.create(body: .init(content: "Lost create " + UUID().uuidString))
        let first = try NoteSyncCoordinator(store: store, service: service)
        await service.loseNextAcknowledgment()
        await first.resume()
        await first.synchronize()
        await first.suspend()
        let lost = try unwrap(await service.receipts.first)
        let pending = try unwrap(try await store.note(localID: note.localID)?.pendingOperation)
        XCTAssertEqual(pending.reservedCreateID(actorID: service.scope.actorID), lost.assetID)
        _ = try await store.saveBody(localID: note.localID, body: .init(content: "Later mobile draft"))
        let root = store.directoryURL.deletingLastPathComponent()
        try await store.close()

        let (other, writer) = try await fixture()
        let remote = try await writer.detail(assetID: lost.assetID)
        let imported = try unwrap(try await other.applyRemote(remote, localID: nil, expectedGeneration: nil))
        let changed = try await other.saveBody(localID: imported.localID, body: .init(content: "Later remote update"))
        let edit = try unwrap(NoteSyncPayload.operation(for: changed, operationID: UUID().uuidString))
        let updated = try await writer.send(edit)
        try await other.close()

        let reopened = try await NoteLocalStore.open(rootURL: root, scope: service.scope)
        let conflict = try await observeScheduledRetry(store: reopened, service: service, localID: note.localID) {
            $0.syncIssue == "conflict" && $0.remoteSnapshot != nil
        }
        XCTAssertNil(conflict.pendingOperation)
        XCTAssertEqual(conflict.localID, note.localID)
        XCTAssertEqual(conflict.serverAssetID, lost.assetID)
        XCTAssertEqual(conflict.body.content, "Later mobile draft")
        XCTAssertEqual(conflict.baseSyncToken, lost.syncToken)
        XCTAssertEqual(conflict.remoteSnapshot?.syncToken, updated.syncToken)
        XCTAssertEqual(conflict.remoteSnapshot?.body.content.trimmingCharacters(in: .whitespacesAndNewlines), "Later remote update")
        let attempts = await service.operations
        XCTAssertEqual(attempts.map(\.operationID), [lost.operationID, lost.operationID])
        let latest = try await service.detail(assetID: lost.assetID)
        XCTAssertEqual(latest.syncToken, updated.syncToken)
        try await reopened.close()
    }

    func testLiveConcurrentWriterConflictPreservesBothAndCopyDoesNotOverwrite() async throws {
        let (store, service) = try await fixture()
        let note = try await store.create(body: OfflineNoteBody(content: "M1 live conflict base " + UUID().uuidString))
        let sync = try NoteSyncCoordinator(store: store, service: service)
        await sync.resume(); await sync.synchronize()
        let base = try unwrap(try await store.note(localID: note.localID))
        var other = base
        other.body = OfflineNoteBody(content: "M1 second writer wins")
        other.bodyRevision += 1
        _ = try await service.send(try unwrap(NoteSyncPayload.operation(for: other, operationID: UUID().uuidString)))
        _ = try await store.saveBody(localID: note.localID, body: OfflineNoteBody(content: "M1 local draft kept"))
        await sync.synchronize(forceRetry: true)
        let conflict = try unwrap(try await store.note(localID: note.localID))
        XCTAssertEqual(conflict.body.content, "M1 local draft kept")
        XCTAssertEqual(conflict.remoteSnapshot?.body.content.trimmingCharacters(in: .whitespacesAndNewlines), "M1 second writer wins")
        XCTAssertEqual(conflict.syncIssue, "conflict")
        let copy = try await sync.saveLocalAsNewNote(localID: note.localID)
        await sync.synchronize(forceRetry: true)
        let retained = try unwrap(try await store.note(localID: copy.localID))
        XCTAssertTrue(retained.isSynchronized)
        XCTAssertNotEqual(retained.serverAssetID, base.serverAssetID)
        let remote = try await service.detail(assetID: try unwrap(base.serverAssetID))
        XCTAssertEqual(remote.body.content.trimmingCharacters(in: .whitespacesAndNewlines), "M1 second writer wins")
        await sync.suspend(); try await store.close()
    }

    func testLiveDeleteRestoreRejectsOldBodyBaseline() async throws {
        let (store, service) = try await fixture()
        let note = try await store.create(body: OfflineNoteBody(content: "M1 lifecycle baseline " + UUID().uuidString))
        let sync = try NoteSyncCoordinator(store: store, service: service)
        await sync.resume(); await sync.synchronize(); await sync.suspend()
        let base = try unwrap(try await store.note(localID: note.localID))
        var deleted = base; deleted.desiredLifecycle = .trashed
        let deletion = try await service.send(try unwrap(NoteSyncPayload.operation(for: deleted, operationID: UUID().uuidString)))
        var restore = base; restore.confirmedLifecycle = .trashed; restore.baseSyncToken = deletion.syncToken
        let restored = try await service.send(try unwrap(NoteSyncPayload.operation(for: restore, operationID: UUID().uuidString)))
        XCTAssertNotEqual(restored.syncToken, base.baseSyncToken)
        var old = base; old.bodyRevision += 1; old.body = OfflineNoteBody(content: "must not overwrite restored note")
        do {
            _ = try await service.send(try unwrap(NoteSyncPayload.operation(for: old, operationID: UUID().uuidString)))
            XCTFail("Old body baseline was accepted after delete/restore")
        } catch { XCTAssertEqual(error as? NoteSyncFailure, .staleVersion) }
        try await store.close()
    }
}

// Simulate reopening one second before the persisted retry deadline. Only
// the ordinary foreground pass is started by the test. The coordinator must
// hold the request until due and schedule its own next pass.
func observeScheduledRetry(
    store: NoteLocalStore, service: any NoteSyncServing, localID: String,
    until finished: @Sendable (OfflineNote) -> Bool = { $0.isSynchronized }
) async throws -> OfflineNote {
    let initial = try await store.note(localID: localID)
    let pending = try XCTUnwrap(initial)
    let deadline = try XCTUnwrap(pending.pendingOperation?.nextAttemptAt ?? pending.attachments.first?.nextUploadAttemptAt)
    let clock = NoteSyncTestClock(deadline.addingTimeInterval(-1))
    let coordinator = try NoteSyncCoordinator(store: store, service: service, now: { clock.read() })
    await coordinator.resume()
    await coordinator.synchronize()
    do {
        let before = try await store.note(localID: localID)
        let held = try XCTUnwrap(before)
        XCTAssertEqual(held.pendingOperation, pending.pendingOperation)
        XCTAssertEqual(held.attachments, pending.attachments)
        XCTAssertFalse(finished(held))
        clock.advance(1.1)
        XCTAssertGreaterThanOrEqual(clock.read(), deadline)
        let limit = ContinuousClock.now.advanced(by: .seconds(12))
        while ContinuousClock.now < limit {
            if let current = try await store.note(localID: localID), finished(current) {
                await coordinator.suspend()
                if let id = current.serverAssetID {
                    let rows = try await store.notes()
                    XCTAssertEqual(rows.filter { $0.serverAssetID == id }.map(\.localID), [localID])
                }
                return current
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("The pending note did not advance on its scheduled retry")
        throw URLError(.timedOut)
    } catch {
        await coordinator.suspend()
        throw error
    }
}

private actor M1LiveTransport: NoteSyncServing {
    nonisolated let scope: NoteStoreScope
    private let token: String
    private var loseAcknowledgment = false
    private(set) var operations: [NotePendingOperation] = []
    private(set) var receipts: [NoteSyncReceipt] = []
    init(scope: NoteStoreScope, token: String) { self.scope = scope; self.token = token }
    func loseNextAcknowledgment() { loseAcknowledgment = true }
    func manifest() async throws -> NoteSyncManifest {
        try NoteSyncHTTP.payload(NoteSyncManifest.self, from: await request("/api/cards/sync-manifest"))
    }
    func detail(assetID: String) async throws -> NoteRemoteSnapshot {
        try NoteSyncHTTP.snapshot(from: await request("/api/cards/" + assetID + "?sync=1"), actorID: scope.actorID)
    }
    func send(_ op: NotePendingOperation) async throws -> NoteSyncReceipt {
        operations.append(op)
        let path: String
        switch op.kind {
        case .create: path = "/api/cards"
        case .restore: path = "/api/cards/trash/" + (op.serverAssetID ?? "") + "/restore"
        default: path = "/api/cards/" + (op.serverAssetID ?? "")
        }
        let method = op.kind == .update ? "PUT" : op.kind == .delete ? "DELETE" : "POST"
        let receipt = try NoteSyncHTTP.receipt(from: await request(path, method: method, body: op.requestBody, key: op.operationID))
        receipts.append(receipt)
        if loseAcknowledgment { loseAcknowledgment = false; throw NoteSyncFailure.transient(retryAfter: 60) }
        return receipt
    }
    func upload(_ attachment: NoteLocalAttachment, data: Data) async throws -> NoteSyncUploadReceipt { throw NoteSyncFailure.unsupportedDocument }
    func downloadAttachment(assetID: String, mediaRef: String) async throws -> NoteSyncDownloadedAttachment { throw NoteSyncFailure.unsupportedDocument }
    private func request(_ path: String, method: String = "GET", body: Data? = nil, key: String? = nil) async throws -> Data {
        var req = URLRequest(url: URL(string: scope.environmentID + path)!)
        req.httpMethod = method; req.httpBody = body
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key { req.setValue(key, forHTTPHeaderField: "Idempotency-Key") }
        let (bytes, response) = try await URLSession.shared.data(for: req)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        guard (200..<300).contains(http.statusCode) else { throw NoteSyncHTTP.failure(status: http.statusCode, body: bytes, retryAfter: http.value(forHTTPHeaderField: "Retry-After")) }
        return bytes
    }
}
