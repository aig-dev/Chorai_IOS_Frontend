import CoreData
import Foundation
import XCTest
@testable import CoreFlow

@MainActor
final class NotePageImportTests: XCTestCase {
    private let scope = NoteStoreScope(actorID: "actor-a", environmentID: "local")
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() async throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func snapshot(_ id: String, token: String = "v1", text: String = "remote",
                          lifecycle: NoteLifecycle = .active) -> NoteRemoteSnapshot {
        NoteRemoteSnapshot(assetID: id, syncToken: token,
            body: OfflineNoteBody(title: "Title", content: text, contentJSON: #"[{"type":"image"}]"#, tags: ["one"]),
            lifecycle: lifecycle, isPublic: true, editorAtmosphere: "ink", backgroundMediaRef: "cover",
            backgroundRevision: 7, isPinned: true, rate: 3,
            createdAt: Date(timeIntervalSince1970: 100), updatedAt: Date(timeIntervalSince1970: 200))
    }

    func testPageKeepsDirtyManualOpenAndFirstOccurrenceInServerOrderAcrossReopen() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let opened = try await store.applyRemote(snapshot("opened"), localID: nil, expectedGeneration: nil)
        let edited = try await store.saveBody(localID: XCTUnwrap(opened).localID,
                                              body: OfflineNoteBody(content: "unsent edit"))
        let first = snapshot("z", text: "first", lifecycle: .trashed)
        let page = [first, snapshot("opened", token: "v2"), snapshot("a"), snapshot("z", text: "duplicate")]
        let inserted = try await store.insertMissingPage(page)
        XCTAssertEqual(inserted.compactMap(\.serverAssetID), ["z", "a"])
        let note = try XCTUnwrap(inserted.first)
        XCTAssertEqual(note.body, first.body)
        XCTAssertEqual(note.baseSyncToken, first.syncToken)
        XCTAssertEqual(note.confirmedLifecycle, first.lifecycle)
        XCTAssertEqual(note.desiredLifecycle, first.lifecycle)
        XCTAssertEqual(note.isPublic, first.isPublic)
        XCTAssertEqual(note.editorAtmosphere, first.editorAtmosphere)
        XCTAssertEqual(note.backgroundMediaRef, first.backgroundMediaRef)
        XCTAssertEqual(note.backgroundRevision, first.backgroundRevision)
        XCTAssertEqual(note.isPinned, first.isPinned)
        XCTAssertEqual(note.rate, first.rate)
        XCTAssertEqual(note.createdAt, first.createdAt)
        XCTAssertEqual(note.updatedAt, first.updatedAt)
        XCTAssertTrue(inserted.allSatisfy(\.isSynchronized))
        let repeated = try await store.insertMissingPage(page)
        XCTAssertTrue(repeated.isEmpty)
        try await store.close()

        let reopened = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let saved = try await reopened.notes()
        XCTAssertEqual(saved.count, 3)
        XCTAssertTrue(saved.contains(edited))
        for entry in inserted { XCTAssertTrue(saved.contains(entry)) }
        try await reopened.close()
    }

    func testFrozenCreateIsReservedUntilItsReceiptEvenAfterReopen() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let draft = try await store.create(body: OfflineNoteBody(content: "remote"))
        let op = try XCTUnwrap(NoteSyncPayload.operation(for: draft, operationID: "create-in-flight"))
        let frozen = try await store.freeze(localID: draft.localID, operation: op, expectedGeneration: draft.generation)
        try await store.close()

        let reopened = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let mine = "ast_i_c57c61b283f542050e921f4637e401bb21bead4eb8accaeb"
        let page = [snapshot(mine), snapshot("other"), snapshot(mine)]
        let inserted = try await reopened.insertMissingPage(page)
        XCTAssertEqual(inserted.compactMap(\.serverAssetID), ["other"])
        let detail = try await reopened.applyRemote(page[0], localID: nil, expectedGeneration: nil)
        XCTAssertNil(detail)
        let saved = try await reopened.note(localID: draft.localID)
        XCTAssertEqual(saved, frozen)
        let bound = try await reopened.acknowledge(localID: draft.localID, receipt: .init(
            operationID: op.operationID, assetID: mine, syncToken: "v1",
            noteDocumentVersionID: "nv", lifecycle: .active))
        XCTAssertEqual(bound.serverAssetID, mine)
        XCTAssertTrue(bound.isSynchronized)
        let repeated = try await reopened.insertMissingPage(page)
        XCTAssertTrue(repeated.isEmpty)
        try await reopened.close()
    }

    func testPageCannotSupersedePurgeConflictOrDeniedAccess() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let rows = try await store.insertMissingPage([
            snapshot("purging", lifecycle: .trashed), snapshot("edited"), snapshot("denied")
        ])
        guard rows.count == 3 else { return XCTFail("Expected three distinct notes") }
        let attempt = try await store.beginPurge(localID: rows[0].localID, baseSyncToken: "v1")
        let edit = try await store.saveBody(localID: rows[1].localID, body: OfflineNoteBody(content: "unsent"))
        let conflict = try await store.applyRemote(snapshot("edited", token: "v2"), localID: edit.localID,
                                                   expectedGeneration: edit.generation)
        XCTAssertEqual(conflict?.syncIssue, "conflict")
        try await store.recordSyncIssue(localID: rows[2].localID, issue: "permission_denied")
        let before = try await store.notes()
        let inserted = try await store.insertMissingPage([
            snapshot("purging", token: "v3"), snapshot("new"), snapshot("edited", token: "v3"), snapshot("denied")
        ])
        XCTAssertEqual(inserted.compactMap(\.serverAssetID), ["new"])
        let late = try await store.applyRemote(snapshot("purging", token: "v3"), localID: attempt.localID,
                                               expectedGeneration: attempt.localGeneration)
        XCTAssertNil(late)
        let after = try await store.notes()
        XCTAssertEqual(after.filter { $0.serverAssetID != "new" }, before)
        try await store.close()
    }

    func testSingleNoteRefreshPreservesIndependentMetadataAfterPageImport() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let rows = try await store.insertMissingPage([snapshot("existing")])
        let first = try XCTUnwrap(rows.first)
        let update = NoteRemoteSnapshot(assetID: "existing", syncToken: "v2", body: OfflineNoteBody(content: "later"),
            lifecycle: .active, isPublic: false, backgroundMediaRef: "older", backgroundRevision: 6)
        let result = try await store.applyRemote(update, localID: first.localID, expectedGeneration: first.generation)
        let refreshed = try XCTUnwrap(result)
        XCTAssertEqual(refreshed.body, update.body)
        XCTAssertEqual(refreshed.bodyRevision, first.bodyRevision + 1)
        XCTAssertEqual(refreshed.backgroundMediaRef, "cover")
        XCTAssertEqual(refreshed.backgroundRevision, 7)
        XCTAssertEqual(refreshed.isPinned, true)
        XCTAssertEqual(refreshed.rate, 3)
        try await store.close()
    }

    func testSameServerIdentityRemainsIndependentAcrossAccountsAndEnvironments() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let original = try await store.insertMissingPage([snapshot("same")])
        for other in [NoteStoreScope(actorID: "actor-b", environmentID: "local"),
                      NoteStoreScope(actorID: "actor-a", environmentID: "other")] {
            let isolated = try await NoteLocalStore.open(rootURL: root, scope: other)
            let inserted = try await isolated.insertMissingPage([snapshot("same", text: "other")])
            XCTAssertEqual(inserted.first?.body.content, "other")
            XCTAssertNotEqual(inserted.first?.localID, original.first?.localID)
            try await isolated.close()
        }
        let retained = try await store.notes()
        XCTAssertEqual(retained, original)
        try await store.close()
    }

    func testConcurrentPagesInsertSharedIdentityExactlyOnce() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let left = [snapshot("left"), snapshot("shared", text: "from left")]
        let right = [snapshot("shared", text: "from right"), snapshot("right")]
        async let first = store.insertMissingPage(left)
        async let second = store.insertMissingPage(right)
        let (a, b) = try await (first, second)
        let committed = a + b
        XCTAssertEqual(committed.count, 3)
        XCTAssertEqual(Set(committed.compactMap(\.serverAssetID)), ["left", "shared", "right"])
        XCTAssertEqual(Set(committed.map(\.localID)).count, 3)
        let saved = try await store.notes()
        XCTAssertEqual(saved.count, 3)
        for note in committed { XCTAssertTrue(saved.contains(note)) }
        try await store.close()
    }

    func testInvalidIdentityEvenOnDuplicateRollsBackWholePage() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        for malformed in [snapshot("valid", token: ""), snapshot("")] {
            do {
                _ = try await store.insertMissingPage([snapshot("valid"), malformed])
                XCTFail("Invalid identity must abort the entire import")
            } catch { XCTAssertEqual(error as? NoteLocalStoreError, .invalidIdentity) }
        }
        _ = try await store.insertMissingPage([snapshot("later")])
        let saved = try await store.notes()
        XCTAssertEqual(saved.compactMap(\.serverAssetID), ["later"])
        try await store.close()
    }

    func testDuplicateStoredServerIdentityFailsClosedWithoutAffectingUnrelatedPages() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        _ = try await store.insertMissingPage([snapshot("existing")])
        let scope = self.scope
        try await store.transaction { context in
            var duplicate = OfflineNote(localID: "different-local-id", body: OfflineNoteBody(content: "duplicate"))
            duplicate.serverAssetID = "existing"
            try NoteLocalStore.write(duplicate, scope: scope, in: context)
        }
        do {
            _ = try await store.insertMissingPage([snapshot("new"), snapshot("existing")])
            XCTFail("An ambiguous stored identity must abort the import")
        } catch { XCTAssertEqual(error as? NoteLocalStoreError, .corruptRecord) }
        let missing = try await store.note(serverAssetID: "new")
        XCTAssertNil(missing)
        let other = try await store.insertMissingPage([snapshot("unrelated")])
        XCTAssertEqual(other.compactMap(\.serverAssetID), ["unrelated"])
        try await store.close()
    }

    func testEmptyPageHonorsStoreLifetime() async throws {
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        let empty = try await store.insertMissingPage([])
        XCTAssertTrue(empty.isEmpty)
        try await store.close()
        do {
            _ = try await store.insertMissingPage([])
            XCTFail("A closed store must reject page imports")
        } catch { XCTAssertEqual(error as? NoteLocalStoreError, .closed) }
    }
}
