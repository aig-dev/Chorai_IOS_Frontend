import XCTest
@testable import CoreFlow

@MainActor
final class MergeSessionStoreCreateTests: XCTestCase {
    func testSingleAnchorNeedsAnExplicitCompanionAndStopsAtEightDistinctNotes() async {
        let service = MockCoreMergeService()
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        let store = makeStore(service: service)
        store.start()
        await waitForMergeStore { store.phase == .selection }
        XCTAssertEqual(store.selectedSources.map(\.assetID), ["ast_anchor"])
        XCTAssertFalse(store.canCreate)
        for i in 1...8 {
            store.toggleSelection(makeMergeSource("note-\(i)"))
            XCTAssertTrue(store.canCreate)
            XCTAssertEqual(store.selectedSources.count, min(1 + i, 8))
        }
        XCTAssertEqual(store.selectedSources.map(\.assetID), ["ast_anchor"] + (1...7).map { "note-\($0)" })
        let calls = await service.createCalls
        XCTAssertTrue(calls.isEmpty)
    }

    func testSelectionKeepsAnchorFirstAndDistinctCompanionOrder() async {
        let service = MockCoreMergeService()
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        let store = makeStore(service: service)
        store.start()
        await waitForMergeStore { store.phase == .selection }

        store.toggleSelection(makeMergeSource("ast_b", preview: "B first"))
        store.toggleSelection(makeMergeSource("ast_anchor", preview: "Duplicate"))
        store.toggleSelection(makeMergeSource("ast_a", preview: "A"))
        store.toggleSelection(makeMergeSource("ast_b", preview: "B duplicate"))
        store.toggleSelection(makeMergeSource("ast_b", preview: "B third"))

        XCTAssertEqual(
            store.selectedSources.map(\.assetID),
            ["ast_anchor", "ast_a", "ast_b"]
        )
        XCTAssertTrue(store.canCreate)
    }

    func testSubjectChangesOrderWithoutChangingTheStartingNoteAndSurvivesRestart() async {
        let service = MockCoreMergeService()
        let persistence = InMemoryMergeSessionPersistence()
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        await service.enqueueCreate(.success(makeMergeJob(status: .artifactReady, artifactID: "artifact_1")))
        await service.enqueueArtifact(.success(makeMergeArtifact()))
        let store = makeStore(service: service, persistence: persistence)
        store.start()
        await waitForMergeStore { store.phase == .selection }
        for id in ["leaf", "wing", "river"] {
            store.toggleSelection(MergeSource(assetID: id, versionID: "v1-" + id, preview: id))
        }
        store.setSubject(assetID: "leaf")
        store.setSubject(assetID: "wing")
        store.toggleSelection(makeMergeSource("ast_anchor"))
        store.toggleSelection(makeMergeSource("river"))
        store.toggleSelection(makeMergeSource("river"))
        store.setSubject(assetID: "unknown")
        let order = ["wing", "leaf", "ast_anchor", "river"]
        XCTAssertEqual(store.selectedSources.map(\.assetID), order)
        store.create()
        store.setSubject(assetID: "leaf")
        await waitForMergeStore { store.phase == .ready }
        let calls = await service.createCalls
        XCTAssertEqual(calls.first?.sources.map(\.assetID), order)
        XCTAssertEqual(calls.first?.sources.first?.versionID, "v1-wing")
        await service.enqueueJob(.success(makeMergeJob(status: .artifactReady, artifactID: "artifact_1")))
        await service.enqueueArtifact(.success(makeMergeArtifact()))
        let reopened = makeStore(service: service, persistence: persistence)
        reopened.start()
        await waitForMergeStore { reopened.phase == .ready }
        XCTAssertEqual(reopened.selectedSources.map(\.assetID), order)
        XCTAssertEqual(reopened.anchor.assetID, "ast_anchor")
    }

    func testCreatePersistsStableRequestBeforeServiceCall() async {
        let service = MockCoreMergeService()
        let persistence = InMemoryMergeSessionPersistence()
        let eventLog = LockedMergeEventLog()
        persistence.onSave = { _ in eventLog.append("save") }
        await service.setCreateObserver { _ in eventLog.append("create") }
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        await service.enqueueCreate(
            .success(makeMergeJob(status: .artifactReady, artifactID: "artifact_1"))
        )
        await service.enqueueArtifact(.success(makeMergeArtifact()))
        let store = makeStore(
            service: service,
            persistence: persistence,
            keys: ["create-stable"]
        )
        store.start()
        await waitForMergeStore { store.phase == .selection }
        store.toggleSelection(makeMergeSource("ast_companion"))

        store.create()
        store.create()
        await waitForMergeStore { store.phase == .ready }

        XCTAssertEqual(eventLog.events.first, "save")
        XCTAssertEqual(eventLog.events.filter { $0 == "create" }.count, 1)
        let calls = await service.createCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.idempotencyKey, "create-stable")
        XCTAssertEqual(
            persistence.saves.first?.createRequest.idempotencyKey,
            "create-stable"
        )
        XCTAssertEqual(persistence.saves.first?.jobID, nil)
    }

    func testAmbiguousCreateRetryReusesExactRequest() async {
        let service = MockCoreMergeService()
        let persistence = InMemoryMergeSessionPersistence()
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        await service.enqueueCreate(.failure(.offline))
        await service.enqueueCreate(
            .success(makeMergeJob(status: .artifactReady, artifactID: "artifact_1"))
        )
        await service.enqueueArtifact(.success(makeMergeArtifact()))
        let store = makeStore(
            service: service,
            persistence: persistence,
            keys: ["create-stable", "must-not-be-used"]
        )
        store.start()
        await waitForMergeStore { store.phase == .selection }
        store.toggleSelection(makeMergeSource("ast_companion"))

        store.create()
        await waitForMergeStore { store.phase == .paused(.offline) }
        store.retry()
        await waitForMergeStore { store.phase == .ready }

        let calls = await service.createCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0], calls[1])
        XCTAssertEqual(calls[1].idempotencyKey, "create-stable")
    }

    func testImageInputRejectionClearsUnacceptedRequestAndAllowsNewSelection() async {
        let service = MockCoreMergeService()
        let persistence = InMemoryMergeSessionPersistence()
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        await service.enqueueCreate(.failure(.validation(code: "MERGE_IMAGE_INPUTS_UNAVAILABLE")))
        await service.enqueueCreate(.success(makeMergeJob(status: .artifactReady, artifactID: "artifact_1")))
        await service.enqueueArtifact(.success(makeMergeArtifact()))
        let store = makeStore(service: service, persistence: persistence, keys: ["rejected-image", "new-text-selection"])
        store.start()
        await waitForMergeStore { store.phase == .selection }
        store.toggleSelection(makeMergeSource("ast_image"))
        store.create()
        await waitForMergeStore { store.phase == .paused(.validation(code: "MERGE_IMAGE_INPUTS_UNAVAILABLE")) }

        XCTAssertNil(store.job)
        XCTAssertNil(store.activeSnapshot)
        XCTAssertNil(persistence.snapshot(actorID: "actor_1"))
        XCTAssertEqual(store.selectedSources.map(\.assetID), ["ast_anchor", "ast_image"])
        XCTAssertFalse(store.canCancelCanonicalJob)
        // The UI's Choose notes action must not replay a definitively rejected create.
        store.retry()
        await waitForMergeStore { store.phase == .selection }
        let callsBeforeSelection = await service.createCalls
        XCTAssertEqual(callsBeforeSelection.count, 1)
        store.toggleSelection(makeMergeSource("ast_image"))
        store.toggleSelection(makeMergeSource("ast_text"))
        store.create()
        await waitForMergeStore { store.phase == .ready }
        let calls = await service.createCalls
        XCTAssertEqual(calls.map(\.idempotencyKey), ["rejected-image", "new-text-selection"])
        XCTAssertEqual(calls[1].sources.map(\.assetID), ["ast_anchor", "ast_text"])
    }

    func testUnrecognizedValidationRetainsPendingCreateForRecovery() async {
        let service = MockCoreMergeService()
        let persistence = InMemoryMergeSessionPersistence()
        await service.enqueueCapabilities(.success([makeMergeCapability()]))
        await service.enqueueCreate(.failure(.validation(code: "UNKNOWN_REJECTION")))
        let store = makeStore(service: service, persistence: persistence)
        store.start()
        await waitForMergeStore { store.phase == .selection }
        store.toggleSelection(makeMergeSource("ast_companion"))
        store.create()
        await waitForMergeStore { store.phase == .paused(.validation(code: "UNKNOWN_REJECTION")) }
        XCTAssertNotNil(store.activeSnapshot)
        XCTAssertEqual(persistence.snapshot(actorID: "actor_1"), store.activeSnapshot)
    }

    func testUnavailableCapabilitiesDoNotExposeCreate() async {
        let service = MockCoreMergeService()
        await service.enqueueCapabilities(
            .success([
                makeMergeCapability(enabled: false),
                makeMergeCapability(
                    id: "fragment_only",
                    enabled: true,
                    outputKind: .blockFragment
                )
            ])
        )
        let store = makeStore(service: service)

        store.start()
        await waitForMergeStore {
            store.phase == .failed(.unavailable(code: "merge_disabled"))
        }

        XCTAssertFalse(store.canCreate)
        let createCalls = await service.createCalls
        XCTAssertTrue(createCalls.isEmpty)
    }

    private func makeStore(
        service: MockCoreMergeService,
        persistence: InMemoryMergeSessionPersistence = .init(),
        keys: [String] = ["create-key"]
    ) -> MergeSessionStore {
        var remainingKeys = keys
        return MergeSessionStore(
            actorID: "actor_1",
            anchor: makeMergeSource("ast_anchor", preview: "Anchor"),
            service: service,
            persistence: persistence,
            sleeper: ImmediateMergeSleeper(),
            idempotencyKey: { remainingKeys.removeFirst() },
            pollDelaysNanoseconds: [0],
            maxPollAttempts: 3
        )
    }
}
