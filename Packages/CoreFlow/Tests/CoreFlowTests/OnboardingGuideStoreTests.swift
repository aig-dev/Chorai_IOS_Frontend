import Foundation
import XCTest
@testable import CoreFlow

final class OnboardingGuideStoreTests: XCTestCase {
    @MainActor
    func testNewSessionRequestsV2AndHonorsAV1SessionCreatedConcurrently() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [.success(status(needs: true))]
        service.startResults = [.success(session(state: "elicit_signal"))]
        let store = makeStore(service: service)

        store.load(actorID: "act_1")
        await settle(3)

        XCTAssertEqual(service.startFlowVersions, [2])
        XCTAssertEqual(store.phase, .active)
        XCTAssertEqual(store.session?.state, "elicit_signal")
        XCTAssertTrue(store.shouldGuideLibraryCreation)
        XCTAssertNotNil(store.guideScene)
        XCTAssertEqual(store.contextualTipState, "elicit_signal")
    }

    @MainActor
    func testActiveV1SessionResumesCanonicalCurrentState() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "deepen_signal"))
        ]
        let store = makeStore(service: service)

        store.load(actorID: "act_1")
        await settle(3)

        XCTAssertEqual(service.currentRequestCount, 1)
        XCTAssertTrue(service.startFlowVersions.isEmpty)
        XCTAssertEqual(store.session?.state, "deepen_signal")
        XCTAssertEqual(store.guideScene?.choices.map(\.id), ["accurate"])
    }

    @MainActor
    func testUnknownVersionIsDeferredWithoutMutation() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_web"))
        ]
        service.currentResults = [
            .success(
                session(
                    id: "onb_web",
                    version: 3,
                    state: "product_spark_intro"
                )
            )
        ]
        let store = makeStore(service: service)

        store.load(actorID: "act_1")
        await settle(3)

        XCTAssertEqual(store.phase, .deferred(flowVersion: 3))
        XCTAssertNil(store.guideScene)
        XCTAssertNil(store.contextualTipState)
        XCTAssertTrue(service.startFlowVersions.isEmpty)
        XCTAssertTrue(service.responses.isEmpty)
        XCTAssertTrue(service.skippedSessionIDs.isEmpty)
    }

    @MainActor
    func testLibraryNoteSuccessAdvancesElicitWithExactCreatedContent() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [.success(status(needs: true))]
        service.startResults = [.success(session(state: "elicit_signal"))]
        service.respondResults = [
            .success(session(state: "product_curator_intro"))
        ]
        let persistence = InMemoryOnboardingGuidePersistence()
        let store = makeStore(service: service, persistence: persistence)
        store.load(actorID: "act_1")
        await settle(3)

        let evidence = OnboardingGuideEvidence.noteCreated(
            cardID: "ast_note",
            content: "Keep this Library note"
        )
        store.receive(evidence)
        await settle(3)

        XCTAssertEqual(service.responses.count, 1)
        XCTAssertEqual(service.responses.first?.sessionID, "onb_1")
        XCTAssertEqual(
            service.responses.first?.input,
            .text("Keep this Library note")
        )
        XCTAssertEqual(store.session?.state, "product_curator_intro")
        XCTAssertTrue(
            persistence.pendingEvidence(actorID: "act_1", sessionID: "onb_1").isEmpty
        )
    }

    @MainActor
    func testDeepenUsesExactServerChoice() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [.success(session(state: "deepen_signal"))]
        service.respondResults = [
            .success(session(state: "product_curator_intro"))
        ]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(3)

        store.receive(.deepenChoice(id: "accurate"))
        await settle(3)

        XCTAssertEqual(service.responses.map(\.input), [.choice("accurate")])
        XCTAssertEqual(store.session?.state, "product_curator_intro")
    }

    @MainActor
    func testFlowEvidenceQueuesAndAdvancesInCanonicalOrder() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_curator_intro"))
        ]
        service.respondResults = [
            .success(session(state: "product_explore_card")),
            .success(session(state: "product_spark_intro"))
        ]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(3)

        store.receive(.flowViewed)
        store.receive(.flowCardSaved(assetID: "ast_flow"))
        await settle(6)

        XCTAssertEqual(
            service.responses.map(\.input),
            [
                .choice("activation:flow.viewed"),
                .choice("activation:explore.card_saved")
            ]
        )
        XCTAssertEqual(store.session?.state, "product_spark_intro")
    }

    @MainActor
    func testDuplicateEvidenceSendsOneCanonicalResponse() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_explore_card"))
        ]
        service.respondResults = [
            .success(session(state: "product_spark_intro"))
        ]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(3)

        let evidence = OnboardingGuideEvidence.flowCardDismissed(assetID: "ast_flow")
        store.receive(evidence)
        store.receive(evidence)
        await settle(4)

        XCTAssertEqual(
            service.responses.map(\.input),
            [.choice("activation:explore.card_dismissed")]
        )
    }

    @MainActor
    func testFailedResponseKeepsEvidenceForExplicitRetry() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_explore_card"))
        ]
        service.respondResults = [
            .failure(.offline),
            .success(session(state: "product_spark_intro"))
        ]
        let persistence = InMemoryOnboardingGuidePersistence()
        let store = makeStore(service: service, persistence: persistence)
        store.load(actorID: "act_1")
        await settle(3)

        let evidence = OnboardingGuideEvidence.flowCardSaved(assetID: "ast_flow")
        store.receive(evidence)
        await settle(3)

        XCTAssertEqual(store.lastError, .offline)
        XCTAssertEqual(
            persistence.pendingEvidence(actorID: "act_1", sessionID: "onb_1"),
            [evidence]
        )

        store.retryPendingEvidence()
        await settle(3)

        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.session?.state, "product_spark_intro")
        XCTAssertEqual(service.responses.count, 2)
        XCTAssertTrue(
            persistence.pendingEvidence(actorID: "act_1", sessionID: "onb_1").isEmpty
        )
    }

    @MainActor
    func testFailedInitialNoteResponseExposesRetryableGuide() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [.success(status(needs: true))]
        service.startResults = [.success(session(state: "elicit_signal"))]
        service.respondResults = [.failure(.offline)]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(3)

        store.receive(.noteCreated(cardID: "ast_note", content: "Keep me"))
        await settle(3)

        XCTAssertEqual(store.lastError, .offline)
        XCTAssertNotNil(
            store.guideScene,
            "A failed note response must leave a visible retry path"
        )
    }

    @MainActor
    func testRelaunchReplaysActorSessionScopedPendingEvidence() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_explore_card"))
        ]
        service.respondResults = [
            .success(session(state: "product_spark_intro"))
        ]
        let persistence = InMemoryOnboardingGuidePersistence()
        persistence.savePendingEvidence(
            [.flowCardSaved(assetID: "ast_flow")],
            actorID: "act_1",
            sessionID: "onb_1"
        )
        let store = makeStore(service: service, persistence: persistence)

        store.load(actorID: "act_1")
        await settle(6)

        XCTAssertEqual(
            service.responses.map(\.input),
            [.choice("activation:explore.card_saved")]
        )
        XCTAssertEqual(store.session?.state, "product_spark_intro")
    }

    @MainActor
    func testOfflineSkipHidesGuideAndRetriesOnlyForItsOwnSessionOnReload() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_curator_intro"))
        ]
        service.skipResults = [
            .failure(.offline),
            .success(session(status: "skipped", state: "skipped"))
        ]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(3)

        store.skip()
        await settle(3)
        XCTAssertEqual(store.phase, .skipped)
        XCTAssertEqual(store.lastError, .offline)

        service.statusResults = [.success(status(needs: true, activeSessionID: "onb_1"))]
        service.currentResults = [.success(session(state: "product_curator_intro"))]
        store.load(actorID: "act_1")
        await settle(6)
        XCTAssertEqual(store.phase, .skipped)
        XCTAssertEqual(service.skippedSessionIDs, ["onb_1", "onb_1"])
    }

    @MainActor
    func testPreviousCompletionCannotUnlockNextQueuedResponse() async {
        let current = session(state: "product_curator_intro")
        let service = DeferredOnboardingGuideService(
            status: status(needs: true, activeSessionID: current.sessionID),
            current: current,
            responseCount: 2
        )
        let store = OnboardingGuideStore(
            service: service,
            persistence: InMemoryOnboardingGuidePersistence()
        )
        store.load(actorID: "act_1")
        await settle(3)

        store.receive(.flowViewed)
        store.receive(.flowCardSaved(assetID: "ast_flow"))
        XCTAssertEqual(service.responses.count, 1)
        XCTAssertTrue(store.isSending)

        service.responseSubjects[0].send(
            session(state: "product_explore_card")
        )
        await settle(2)
        XCTAssertEqual(service.responses.count, 2)
        XCTAssertTrue(store.isSending)

        service.responseSubjects[0].send(completion: .finished)
        await settle(2)
        XCTAssertTrue(
            store.isSending,
            "Finishing the previous response must not unlock the next request"
        )

        service.responseSubjects[1].send(
            session(state: "product_spark_intro")
        )
        service.responseSubjects[1].send(completion: .finished)
        await settle(2)
        XCTAssertFalse(store.isSending)
        XCTAssertEqual(store.session?.state, "product_spark_intro")
    }

    @MainActor
    func testSparkMergeAndLibraryCompleteCanonicalV1WithoutRecordReplay() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_spark_intro"))
        ]
        service.respondResults = [
            .success(session(state: "product_spark_results")),
            .success(session(state: "product_save_material")),
            .success(session(state: "product_merge_intro")),
            .success(session(state: "product_merge_preview")),
            .success(session(state: "product_library_intro")),
            .success(session(state: "build_ignite"))
        ]
        service.completeResults = [
            .success(session(status: "completed", state: "completed"))
        ]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(3)

        store.receive(.sparkStarted(assetID: "ast_flow"))
        store.receive(.sparkResultsViewed(activityID: "act_spark"))
        store.receive(.sparkResultSaved(assetID: "ast_result"))
        store.receive(.mergeStarted(jobID: "mjob_1"))
        store.receive(.mergeCommitted(assetID: "ast_merged"))
        await settle(12)

        XCTAssertEqual(store.session?.state, "product_library_intro")
        XCTAssertEqual(service.completedSessionIDs, [])

        store.receive(.libraryViewed)
        await settle(12)

        XCTAssertEqual(
            service.responses.map(\.input),
            [
                .choice("activation:spark.started"),
                .choice("activation:spark.results_viewed"),
                .choice("activation:spark.result_saved"),
                .choice("activation:merge.started"),
                .choice("activation:merge.committed"),
                .choice("activation:library.viewed")
            ]
        )
        XCTAssertEqual(service.completedSessionIDs, ["onb_1"])
        XCTAssertEqual(store.phase, .completed)
        XCTAssertEqual(store.session?.state, "completed")
    }

    @MainActor
    func testLibraryViewedBeforePostCommitSceneIsNotQueued() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_merge_intro"))
        ]
        let persistence = InMemoryOnboardingGuidePersistence()
        let store = makeStore(service: service, persistence: persistence)
        store.load(actorID: "act_1")
        await settle(3)

        store.receive(.libraryViewed)

        XCTAssertTrue(service.responses.isEmpty)
        XCTAssertTrue(
            persistence.pendingEvidence(actorID: "act_1", sessionID: "onb_1").isEmpty,
            "Library must be seen after commit rather than replayed from merge selection"
        )
    }

    @MainActor
    func testMergePreviewAdvancesOnlyFromCommittedCardEvidence() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [
            .success(session(state: "product_merge_preview"))
        ]
        service.respondResults = [
            .success(session(state: "product_library_intro"))
        ]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(3)

        store.receive(.mergeStarted(jobID: "mjob_ready"))
        await settle(2)
        XCTAssertTrue(service.responses.isEmpty)

        store.receive(.mergeCommitted(assetID: "ast_committed"))
        await settle(3)
        XCTAssertEqual(
            service.responses.map(\.input),
            [.choice("activation:merge.committed")]
        )
        XCTAssertEqual(store.session?.state, "product_library_intro")
    }

    @MainActor
    func testRejectedAutomaticCompletionHasAnExplicitRetryWithoutResubmittingUserInput() async {
        for version in [1, 2] {
            let service = MockOnboardingGuideService()
            service.statusResults = [.success(status(needs: true, activeSessionID: "onb_1"))]
            service.currentResults = [.success(session(version: version, state: "build_ignite"))]
            service.completeResults = [
                .failure(.rejected), .success(session(version: version, status: "completed", state: "completed"))
            ]
            let store = makeStore(service: service)
            store.load(actorID: "act")
            await settle(5)
            XCTAssertTrue(store.canRetryGuideRequest)
            store.retryPendingEvidence()
            await settle(5)
            XCTAssertEqual(store.phase, .completed)
            XCTAssertFalse(store.canRetryGuideRequest)
            XCTAssertTrue(service.responses.isEmpty)
            XCTAssertEqual(service.completedSessionIDs, ["onb_1", "onb_1"])
        }
    }

    @MainActor
    func testCompletionFailureKeepsBuildIgniteRetryable() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [
            .success(status(needs: true, activeSessionID: "onb_1"))
        ]
        service.currentResults = [.success(session(state: "build_ignite"))]
        service.completeResults = [
            .failure(.offline),
            .success(session(status: "completed", state: "completed"))
        ]
        let store = makeStore(service: service)
        store.load(actorID: "act_1")
        await settle(4)

        XCTAssertEqual(store.phase, .active)
        XCTAssertEqual(store.lastError, .offline)
        XCTAssertNotNil(store.guideScene)

        store.retryPendingEvidence()
        await settle(4)

        XCTAssertEqual(service.completedSessionIDs, ["onb_1", "onb_1"])
        XCTAssertEqual(store.phase, .completed)
    }

    @MainActor
    func testFreshAndPersistedV1NotesSendOnlyAScalarBoundedExcerptAndDiscardRejections() async {
        let text = "  " + String(repeating: "🧑🏽‍💻", count: 900) + " trailing text"
        let excerpt = String(text.dropFirst(2).unicodeScalars.prefix(2000))
        for restored in [false, true] {
            let service = MockOnboardingGuideService()
            let persistence = InMemoryOnboardingGuidePersistence()
            let note = OnboardingGuideEvidence.noteCreated(cardID: "test", content: text)
            if restored { persistence.savePendingEvidence([note], actorID: "act", sessionID: "onb_1") }
            service.statusResults = [.success(status(needs: true, activeSessionID: "onb_1"))]
            service.currentResults = [.success(session(state: "elicit_signal"))]
            service.respondResults = [.failure(.offline), .failure(.rejected), .success(session(state: "deepen_signal"))]
            let store = makeStore(service: service, persistence: persistence)
            store.load(actorID: "act")
            await settle(6)
            if !restored { store.receive(note) }
            await settle(4)
            XCTAssertEqual(service.responses.first?.input, .text(excerpt))
            XCTAssertEqual(persistence.pendingEvidence(actorID: "act", sessionID: "onb_1"),
                           [.noteCreated(cardID: "test", content: excerpt)])
            store.retryPendingEvidence()
            await settle(4)
            XCTAssertEqual(store.lastError, .rejected)
            XCTAssertEqual(persistence.pendingEvidence(actorID: "act", sessionID: "onb_1"), [])
            store.retryPendingEvidence()
            store.receive(.noteCreated(cardID: "new", content: "new note"))
            await settle(4)
            XCTAssertEqual(service.responses.map(\.input), [.text(excerpt), .text(excerpt), .text("new note")])
            XCTAssertEqual(store.contextualTipState, "deepen_signal")
        }
    }

    @MainActor
    func testFreshV2FollowsGoScenesAndCompletesWithExpectedStateForEachRealAction() async {
        let steps = [
            ("opening_statement", "begin"), ("opening_domains", "domains:Art,Culture,Literature"),
            ("explore_card_intro", "continue"), ("explore_react", "activation:explore.card_liked"),
            ("explore_save", "activation:explore.card_saved"), ("explore_view_toggle", "activation:explore.view_toggled"),
            ("spark_start", "activation:spark.started"), ("spark_again", "activation:spark.result_sparked"),
            ("spark_save_result", "activation:spark.result_saved"), ("spark_history_node", "activation:spark.history_node_selected"),
            ("spark_exit_home", "activation:spark.exit_home"), ("library_memory", "activation:library.viewed"),
            ("library_create_note", "activation:library.note_create_started"), ("editor_atmosphere", "activation:editor.atmosphere_opened"),
            ("editor_atmosphere_select", "activation:editor.atmosphere_selected"),
            ("editor_privacy", "continue"), ("editor_link", "continue"), ("editor_background", "continue"),
            ("editor_tags", "continue"), ("editor_content", "continue"), ("editor_save", "activation:editor.note_saved"),
            ("library_card_menu", "activation:library.card_menu_opened"), ("merge_start", "activation:merge.opened"),
            ("merge_select_card", "activation:merge.card_selected"), ("merge_submit", "activation:merge.started"),
            ("chora_status", "go_explore")
        ]
        let scenes = steps.map { state, id in
            let event = id.hasPrefix("activation:") ? String(id.dropFirst("activation:".count)) : nil
            return session(version: 2, state: state, choices: event == nil && state != "opening_domains" ? [id] : [],
                           completeOn: state == "explore_react" ? ["explore.card_reacted"] : event.map { [$0] } ?? [])
        }
        let service = MockOnboardingGuideService()
        service.statusResults = [.success(status(needs: true))]
        service.startResults = [.success(scenes[0])]
        service.respondResults = scenes.dropFirst().map { .success($0) } + [.success(session(version: 2, state: "build_ignite"))]
        service.completeResults = [.success(session(version: 2, status: "completed", state: "build_ignite"))]
        let store = makeStore(service: service)
        store.load(actorID: "act")
        await settle(4)
        for (state, id) in steps {
            XCTAssertEqual(store.contextualTipState, state)
            store.choose("wrong choice")
            store.activate("wrong.event")
            store.receive(.noteCreated(cardID: "test", content: "private"))
            switch state {
            case "opening_domains": store.submitInterests([" Art ", "Culture", "Literature", "Music"])
            case "explore_save": store.receive(.flowCardSaved(assetID: "example"))
            case "spark_start": store.receive(.sparkStarted(assetID: "example"))
            case "spark_save_result": store.receive(.sparkResultSaved(assetID: "example"))
            case "library_memory": store.receive(.libraryViewed)
            case "merge_submit": store.receive(.mergeStarted(jobID: "example"))
            default:
                if id.hasPrefix("activation:") { store.activate(String(id.dropFirst("activation:".count))) }
                else { store.choose(id) }
            }
            await settle(5)
        }
        XCTAssertEqual(service.startFlowVersions, [2])
        XCTAssertEqual(service.expectedStates, steps.map(\.0))
        XCTAssertEqual(service.responses.map(\.input), steps.map { .choice($0.1) })
        XCTAssertEqual(service.completedSessionIDs, ["onb_1"])
        XCTAssertEqual(store.phase, .completed)
    }

    @MainActor
    func testResumeV2SkipsOnlyDomainsAndPrunesOldEvidenceOnAuthoritativeAdvance() async {
        let service = MockOnboardingGuideService()
        let persistence = InMemoryOnboardingGuidePersistence()
        persistence.savePendingEvidence([.sceneResponse(state: "opening_statement", choiceID: "begin")],
                                        actorID: "act", sessionID: "onb_web")
        service.statusResults = [.success(status(needs: true, activeSessionID: "onb_web"))]
        service.currentResults = [.success(session(id: "onb_web", version: 2, state: "opening_domains"))]
        service.respondResults = [.success(session(id: "onb_web", version: 2, state: "editor_save"))]
        let store = makeStore(service: service, persistence: persistence)
        store.load(actorID: "act")
        await settle(4)
        XCTAssertTrue(service.responses.isEmpty)
        store.submitInterests([])
        await settle(4)
        XCTAssertEqual(service.responses.map(\.input), [.skip])
        XCTAssertEqual(service.expectedStates, ["opening_domains"])
        XCTAssertEqual(store.contextualTipState, "editor_save")
        XCTAssertTrue(service.skippedSessionIDs.isEmpty)
        XCTAssertTrue(service.startFlowVersions.isEmpty)
    }

    @MainActor
    func testStaleResponseRefreshesStatusAndNeverReplaysAgainstNewSession() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [.success(status(needs: true, activeSessionID: "old")),
                                 .success(status(needs: true, activeSessionID: "new"))]
        service.currentResults = [.success(session(id: "old", version: 2, state: "opening_domains")),
                                  .success(session(id: "new", version: 1, state: "product_spark_intro"))]
        service.respondResults = [.failure(.stale)]
        let store = makeStore(service: service)
        store.load(actorID: "act")
        await settle(4)
        store.submitInterests(["Art"])
        await settle(6)
        XCTAssertEqual(service.expectedStates, ["opening_domains"])
        XCTAssertEqual(store.session?.sessionID, "new")
        XCTAssertEqual(store.contextualTipState, "product_spark_intro")
    }

    @MainActor
    func testStaleCurrentRefetchesTerminalStatusWithoutStartingAgain() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [.success(status(needs: true, activeSessionID: "old")),
                                 .success(.init(completed: true, needsOnboarding: false, latestSessionID: "old",
                                                activeSessionID: nil, status: "skipped", state: nil))]
        service.currentResults = [.failure(.stale)]
        let store = makeStore(service: service)
        store.load(actorID: "act")
        await settle(8)
        XCTAssertEqual(service.statusRequestCount, 2)
        XCTAssertEqual(store.phase, .skipped)
        XCTAssertTrue(service.startFlowVersions.isEmpty)
    }

    @MainActor
    func testRepeatedConflictHasABoundedRefreshAndCanBeRetriedManually() async {
        let service = MockOnboardingGuideService()
        service.statusResults = Array(repeating: .success(status(needs: true, activeSessionID: "old")), count: 3)
        service.currentResults = [.failure(.stale), .failure(.stale), .success(session(state: "elicit_signal"))]
        let store = makeStore(service: service)
        store.load(actorID: "act")
        await settle(12)
        XCTAssertEqual(service.statusRequestCount, 2)
        XCTAssertEqual(store.phase, .unavailable)
        store.retryPendingEvidence()
        await settle(5)
        XCTAssertEqual(store.contextualTipState, "elicit_signal")
    }

    @MainActor
    func testRegistrationSelectionAndExplicitSkipAreConsumedOnceOnlyForTheCurrentActor() async {
        for values in [[], ["Art", "Culture"]] {
            let service = MockOnboardingGuideService()
            service.statusResults = [.success(status(needs: true))]
            service.startResults = [.success(session(version: 2, state: "opening_statement", choices: ["begin"]))]
            service.respondResults = [.success(session(version: 2, state: "opening_domains")),
                                      .success(session(version: 2, state: "explore_card_intro"))]
            let store = makeStore(service: service)
            store.load(actorID: "act")
            store.useRegistrationInterests(values, actorID: "act")
            store.useRegistrationInterests(["Other"], actorID: "wrong")
            await settle(5)
            XCTAssertTrue(service.responses.isEmpty)
            store.choose("begin")
            await settle(6)
            XCTAssertEqual(service.responses.map(\.input), [.choice("begin"), values.isEmpty ? .skip : .choice("domains:Art,Culture")])
            XCTAssertEqual(store.contextualTipState, "explore_card_intro")
        }
    }

    @MainActor
    func testRegistrationHandoffSurvivesStatusFailureForTheSameActorOnly() async {
        for duringLoad in [false, true] {
            for values in [["Art"], []] {
                let service = MockOnboardingGuideService()
                service.statusResults = [.failure(.offline), .success(status(needs: true))]
                service.startResults = [.success(session(version: 2, state: "opening_statement", choices: ["begin"]))]
                service.respondResults = [.success(session(version: 2, state: "opening_domains")),
                                          .success(session(version: 2, state: "explore_card_intro"))]
                let store = makeStore(service: service)
                store.load(actorID: "act")
                if duringLoad { store.useRegistrationInterests(values, actorID: "act") }
                await settle(5)
                XCTAssertEqual(store.phase, .unavailable)
                if !duringLoad { store.useRegistrationInterests(values, actorID: "act") }
                store.retryPendingEvidence()
                await settle(5)
                store.choose("begin")
                await settle(7)
                XCTAssertEqual(service.responses.map(\.input), [.choice("begin"), values.isEmpty ? .skip : .choice("domains:Art")])
            }
        }
        let service = MockOnboardingGuideService()
        service.statusResults = [.failure(.offline), .success(status(needs: true))]
        service.startResults = [.success(session(version: 2, state: "opening_domains"))]
        let store = makeStore(service: service)
        store.load(actorID: "a")
        store.useRegistrationInterests(["Private"], actorID: "a")
        await settle(5)
        store.load(actorID: "b")
        await settle(5)
        XCTAssertTrue(service.responses.isEmpty)
    }

    @MainActor
    func testRegistrationDomainsUseThreeFullLengthLabelsOrSkipUnrepresentableChoices() async {
        let domains = (1...9).map { String(repeating: "音", count: 63) + String($0) }
        let longest = (1...9).map { String(repeating: "音", count: 127) + String($0) }
        for values in [Array(domains.prefix(1)), Array(domains.prefix(3)), domains, longest, ["Music, Dance"]] {
            let service = MockOnboardingGuideService()
            service.statusResults = [.success(status(needs: true))]
            service.startResults = [.success(session(version: 2, state: "opening_domains"))]
            service.respondResults = [.success(session(version: 2, state: "explore_card_intro"))]
            let store = makeStore(service: service)
            store.load(actorID: "a")
            store.useRegistrationInterests(values, actorID: "a")
            await settle(7)
            XCTAssertEqual(service.responses.map(\.input), [
                values[0].contains(",") ? .skip : .choice("domains:" + values.prefix(3).joined(separator: ","))
            ])
            XCTAssertEqual(store.contextualTipState, "explore_card_intro")
        }
    }

    @MainActor
    func testStaleSkipDoesNotReopenOrSkipAnotherDevicesNewSession() async {
        let service = MockOnboardingGuideService()
        service.statusResults = [.success(status(needs: true, activeSessionID: "old")),
                                 .success(status(needs: true, activeSessionID: "new"))]
        service.currentResults = [.success(session(id: "old", state: "elicit_signal")),
                                  .success(session(id: "new", version: 2, state: "opening_statement"))]
        service.skipResults = [.failure(.stale)]
        let store = makeStore(service: service)
        store.load(actorID: "a")
        await settle(5)
        store.skip()
        await settle(7)
        XCTAssertEqual(store.phase, .skipped)
        XCTAssertEqual(service.skippedSessionIDs, ["old"])
    }

    @MainActor
    func testInFlightV2EventsRequireNewSceneMetadataAndDoNotCrossSessions() async {
        let service = DeferredOnboardingGuideService(
            status: status(needs: true, activeSessionID: "onb_1"),
            current: session(version: 2, state: "library_card_menu", completeOn: ["library.card_menu_opened"]),
            responseCount: 3
        )
        let store = OnboardingGuideStore(service: service, persistence: InMemoryOnboardingGuidePersistence())
        store.load(actorID: "act")
        await settle(5)
        store.activate("library.card_menu_opened")
        store.activate("merge.opened")
        store.activate("merge.card_selected")
        XCTAssertEqual(service.responses.count, 1)
        service.responseSubjects[0].send(session(version: 2, state: "merge_start", completeOn: ["merge.opened"]))
        await settle(3)
        XCTAssertEqual(service.responses.map(\.1), [.choice("activation:library.card_menu_opened"), .choice("activation:merge.opened")])
        service.responseSubjects[1].send(session(version: 2, state: "editor_save", completeOn: ["editor.note_saved"]))
        await settle(3)
        XCTAssertEqual(service.responses.count, 2)
        XCTAssertEqual(store.contextualTipState, "editor_save")
    }

    @MainActor
    private func makeStore(
        service: MockOnboardingGuideService,
        persistence: OnboardingGuidePersisting = InMemoryOnboardingGuidePersistence()
    ) -> OnboardingGuideStore {
        OnboardingGuideStore(service: service, persistence: persistence)
    }

    private func status(
        needs: Bool,
        activeSessionID: String? = nil
    ) -> OnboardingStatusSnapshot {
        OnboardingStatusSnapshot(
            completed: !needs,
            needsOnboarding: needs,
            latestSessionID: activeSessionID,
            activeSessionID: activeSessionID,
            status: activeSessionID == nil ? nil : "active",
            state: nil
        )
    }

    private func session(
        id: String = "onb_1",
        version: Int = 1,
        status: String = "active",
        state: String,
        choices ids: [String] = [],
        completeOn: [String] = []
    ) -> OnboardingGuideSession {
        let choices = state == "deepen_signal"
            ? [OnboardingGuideChoice(id: "accurate", label: "Close enough")]
            : ids.map { OnboardingGuideChoice(id: $0, label: $0) }
        return OnboardingGuideSession(
            sessionID: id,
            flowKey: "onboarding_conversation",
            flowVersion: version,
            status: status,
            state: state,
            scene: OnboardingGuideScene(
                speaker: "chora",
                text: "Guide \(state)",
                inputMode: choices.isEmpty ? "choice" : "choice_or_text",
                choices: choices,
                canSkip: true,
                nextRoute: "explore",
                presentation: "guide_overlay",
                targetAnchor: nil,
                placement: nil,
                spotlight: false,
                choraMode: "guide",
                completeOn: completeOn
            )
        )
    }

    @MainActor
    private func settle(_ turns: Int) async {
        for _ in 0..<turns {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }
}
