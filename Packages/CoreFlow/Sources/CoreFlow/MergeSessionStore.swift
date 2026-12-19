import Combine
import Foundation

@usableFromInline
enum MergePollDelayJitter {
    @usableFromInline
    static let productionFactorRange = 0.85...1.15

    @usableFromInline
    static func applying(to delay: UInt64, factor: Double) -> UInt64 {
        precondition(productionFactorRange.contains(factor))
        guard delay > 0 else { return 0 }
        return UInt64((Double(delay) * factor).rounded())
    }
}

public enum MergeSessionPhase: Equatable, Sendable {
    case idle
    case checkingAvailability
    case selection
    case creating
    case weaving(MergeJobStatus)
    case loadingArtifact
    case ready
    case committing
    case paused(CoreMergeError)
    case failed(CoreMergeError)
    case cancelling
    case cancelled
    case completed(assetID: String?)
}

public enum MergeNotFoundResource: Equatable, Sendable {
    case jobStatus
    case artifact
}

@MainActor
public final class MergeSessionStore: ObservableObject {
    @Published public private(set) var anchor: MergeSource
    @Published public private(set) var selectedSources: [MergeSource]
    @Published public private(set) var capabilities: [MergeCapability] = []
    @Published public private(set) var job: MergeJob?
    @Published public private(set) var artifact: MergeArtifact?
    @Published public private(set) var artifactDraft: MergeArtifactDraftSnapshot?
    @Published public private(set) var artifactDraftSyncState: MergeDraftSyncState = .clean
    @Published public private(set) var artifactActionError: CoreMergeError?
    @Published public private(set) var notFoundResource: MergeNotFoundResource?
    @Published public private(set) var phase: MergeSessionPhase = .idle
    @Published public var titleOverride = ""
    @Published public private(set) var isOperationInFlight = false
    private(set) var createResponseCount = 0
    private(set) var statusResponseCount = 0
    private(set) var cancelledStatusResponseDiscardCount = 0

    public var requiresAIProcessingChoice: Bool { service.requiresAIProcessingChoice }

    public var canCreate: Bool {
        canRunRemoteWork
            && phase == .selection
            && isMergeAvailable
            && (2...8).contains(selectedSources.count)
            && !isOperationInFlight
    }

    public var isMergeAvailable: Bool {
        capabilities.contains {
            $0.isEnabled && $0.outputKind == .document
        }
    }

    public var activeSnapshot: MergeSessionSnapshot? {
        snapshot
    }

    public var canCancelCanonicalJob: Bool {
        canonicalJobIDForCancellation != nil
    }

    public var isTitleOverrideLocked: Bool {
        snapshot?.commitRequest != nil
    }

    private let actorID: String
    private let service: any CoreMergeServing
    private let persistence: any MergeSessionPersisting
    /// One job owns canonical preparation and its editor's reusable pure decode.
    public let editorWorker: MergeArtifactEditorWorker
    private let sleeper: any MergeSleeping
    private let pollingGate: MergePollingGate?
    private let queueCommittedNote: @MainActor (String, String) throws -> Void
    private let resumePersistedSession: Bool
    private let idempotencyKey: () -> String
    private let pollDelaysNanoseconds: [UInt64]
    private let pollDelayJitter: (UInt64) -> UInt64
    private let maxPollAttempts: Int

    private var snapshot: MergeSessionSnapshot?
    private var operationTask: Task<Void, Never>?
    private var draftDebounceTask: Task<Void, Never>?
    private var activeDraftSaveTask: Task<MergeArtifact, Error>?
    private var activeDraftSaveToken: UUID?
    private var conflictServerArtifact: MergeArtifact?
    private var draftLifetimeGeneration = 0
    private var pendingSaveWasAttempted = false
    private var isNetworkAvailable = true
    private var hasStarted = false
    private var isLifetimeInvalidated = false
    private var isLocalEditorDraining = false

    private var canRunRemoteWork: Bool {
        !isLifetimeInvalidated && !isLocalEditorDraining
    }

    private static let artifactDraftDebounceNanoseconds: UInt64 = 600_000_000

    public init(
        actorID: String,
        anchor: MergeSource,
        service: any CoreMergeServing,
        persistence: any MergeSessionPersisting,
        sleeper: any MergeSleeping = SystemMergeSleeper(),
        pollingGate: MergePollingGate? = nil,
        resumePersistedSession: Bool = true,
        queueCommittedNote: @escaping @MainActor (String, String) throws -> Void = { _, _ in },
        idempotencyKey: @escaping () -> String = {
            "ios-merge-\(UUID().uuidString)"
        },
        pollDelaysNanoseconds: [UInt64] = [
            500_000_000,
            750_000_000,
            1_000_000_000,
            1_500_000_000,
            2_000_000_000
        ],
        pollDelayJitter: @escaping (UInt64) -> UInt64 = { delay in
            MergePollDelayJitter.applying(
                to: delay,
                factor: Double.random(
                    in: MergePollDelayJitter.productionFactorRange
                )
            )
        },
        // About 356 seconds with the default backoff: enough for the frozen
        // three-provider Merge routes when every provider uses its 90s bound.
        maxPollAttempts: Int = 180,
        editorWorker: MergeArtifactEditorWorker = MergeArtifactEditorWorker()
    ) {
        self.actorID = actorID
        self.anchor = anchor
        self.selectedSources = [anchor]
        self.service = service
        self.persistence = persistence
        self.editorWorker = editorWorker
        self.sleeper = sleeper
        self.pollingGate = pollingGate
        self.queueCommittedNote = queueCommittedNote
        self.resumePersistedSession = resumePersistedSession
        self.idempotencyKey = idempotencyKey
        self.pollDelaysNanoseconds = pollDelaysNanoseconds
        self.pollDelayJitter = pollDelayJitter
        self.maxPollAttempts = max(0, maxPollAttempts)
    }

    public var isAwaitingOriginalResult: Bool {
        guard let status = snapshot?.lastStatus else { return false }
        return Self.awaitingReceipt(status, snapshot?.lastErrorCode)
    }

    private static func awaitingReceipt(_ status: MergeJobStatus, _ code: String?) -> Bool {
        (status == .planned && code == "TEXT_RESULT_UNCONFIRMED")
            || ((status == .generating || status == .planned) && code == "IMAGE_RESULT_UNCONFIRMED")
    }

    @Published public private(set) var recoveredOriginalImage = false
    private var resumedRunningJob = false

    public var needsImageAnalysis: Bool {
        snapshot?.lastStatus == .failed && snapshot?.lastErrorCode == "MEDIA_UNDERSTANDING_UNAVAILABLE"
    }

    public var pendingImage: (source: Int, unit: Int)? {
        guard needsImageAnalysis, let position = MergeJob.imagePosition(snapshot?.pendingMedia),
              position.source <= selectedSources.count else { return nil }
        return position
    }

    public var isProcessingDenied: Bool {
        snapshot?.lastStatus == .failed && snapshot?.lastErrorCode == "AI_PROCESSING_DENIED"
    }

    public func start() {
        guard canRunRemoteWork, !hasStarted else { return }
        hasStarted = true

        if resumePersistedSession,
           let restored = persistence.snapshot(actorID: actorID) {
            restore(restored)
            if let committedAssetID = restored.committedAssetID {
                completeCommittedNote(committedAssetID)
                return
            }
            if restored.lastStatus == .failed {
                phase = .failed(.server(code: restored.lastErrorCode))
                return
            }
            if let jobID = restored.jobID {
                phase = restored.lastStatus == .committing
                    ? .committing
                    : .weaving(restored.lastStatus ?? .created)
                launch { store in
                    await store.reconcile(jobID: jobID)
                }
            } else if requiresAIProcessingChoice {
                // An unresolved creation might never have reached the server.
                phase = .paused(.interrupted)
            } else {
                phase = .creating
                launch { store in
                    await store.submitCreate(restored.createRequest)
                }
            }
            return
        }

        phase = .checkingAvailability
        launch { store in
            await store.checkAvailability()
        }
    }

    public func toggleSelection(_ source: MergeSource) {
        guard
            canRunRemoteWork,
            phase == .selection,
            source.assetID != anchor.assetID
        else {
            return
        }

        if let index = selectedSources.firstIndex(
            where: { $0.assetID == source.assetID }
        ) {
            selectedSources.remove(at: index)
        } else if selectedSources.count < 8 {
            selectedSources.append(source)
        }
    }

    public func setSubject(assetID: String) {
        guard canRunRemoteWork, phase == .selection,
              let source = selectedSources.first(where: { $0.assetID == assetID }) else { return }
        selectedSources = MergeSourceOrdering.ordered(anchor: source, companions: selectedSources)
    }

    public func create() {
        guard canCreate else { return }

        let request = MergeCreateRequest(
            sources: selectedSources,
            capability: "auto",
            idempotencyKey: idempotencyKey(),
            context: [
                "client": .string("ios"),
                "surface": .string("merge_lifecycle")
            ]
        )
        let value = MergeSessionSnapshot(
            actorID: actorID,
            anchorAssetID: anchor.assetID,
            anchorPreview: anchor.preview,
            createRequest: request,
            selectedCapability: nil,
            jobID: nil,
            lastStatus: nil,
            artifactID: nil,
            commitRequest: nil,
            committedAssetID: nil
        )
        snapshot = value
        persistence.save(value)
        phase = .creating
        launch { store in
            await store.submitCreate(request)
        }
    }

    public func retry() {
        guard canRunRemoteWork, !isOperationInFlight, !isProcessingDenied else { return }
        notFoundResource = nil

        guard let snapshot else {
            phase = .checkingAvailability
            launch { store in
                await store.checkAvailability()
            }
            return
        }

        if let assetID = snapshot.committedAssetID {
            completeCommittedNote(assetID)
            return
        }
        if snapshot.lastStatus == .failed {
            retryGeneration()
            return
        }

        let shouldReplayCommit = snapshot.lastStatus == .artifactReady
            || snapshot.lastStatus == .committedCard
        if let commitRequest = snapshot.commitRequest, shouldReplayCommit {
            phase = .committing
            launch { store in
                await store.submitRecoveredCommit(
                    jobID: snapshot.jobID ?? "",
                    request: commitRequest,
                    reconcileConflict: true
                )
            }
            return
        }

        if let jobID = snapshot.jobID {
            phase = snapshot.lastStatus == .committing
                ? .committing
                : .weaving(snapshot.lastStatus ?? .created)
            launch { store in
                await store.reconcile(jobID: jobID)
            }
        } else {
            phase = .creating
            launch { store in
                await store.submitCreate(snapshot.createRequest)
            }
        }
    }

    public func cancel() {
        guard
            canRunRemoteWork,
            let jobID = canonicalJobIDForCancellation
        else {
            return
        }

        notFoundResource = nil
        phase = .cancelling
        launch { store in
            await store.submitCancel(jobID: jobID)
        }
    }

    public func discardArtifact() {
        guard
            canRunRemoteWork,
            !isOperationInFlight,
            phase == .ready,
            artifact != nil,
            let job,
            job.status.canCancel,
            snapshot != nil
        else {
            return
        }

        artifactActionError = nil
        phase = .cancelling
        launch { store in
            await store.submitArtifactDiscard(jobID: job.jobID)
        }
    }

    public func updateArtifactDraft(
        documentJSON: Data,
        preservationManifest: Data
    ) {
        guard
            !isLifetimeInvalidated,
            phase == .ready,
            var current = artifactDraft,
            current.documentJSON != documentJSON
                || current.preservationManifest != preservationManifest
        else {
            return
        }

        current = enqueueDraftMutation(
            current: current,
            documentJSON: documentJSON,
            tags: current.tags,
            preservationManifest: preservationManifest
        )
        persistArtifactDraft(current, invalidatingCommitRequest: true)
        scheduleDraftSynchronizationIfEligible()
    }

    public func updateArtifactTags(_ tags: [String]) {
        let normalized = CardEditingTag.normalize(tags)
        guard
            !isLifetimeInvalidated,
            phase == .ready,
            var current = artifactDraft,
            current.tags != normalized
        else {
            return
        }

        current = enqueueDraftMutation(
            current: current,
            documentJSON: current.documentJSON,
            tags: normalized,
            preservationManifest: current.preservationManifest
        )
        persistArtifactDraft(current, invalidatingCommitRequest: true)
        scheduleDraftSynchronizationIfEligible()
    }

    public func flushArtifactDraft() async throws -> MergeArtifact {
        draftDebounceTask?.cancel()
        draftDebounceTask = nil
        return try await synchronizeArtifactDraft()
    }

    private var revisingImage = false

    private func isCurrentImageBase(_ base: MergeArtifact, generation: Int) -> Bool {
        shouldAcceptAsyncResult && generation == draftLifetimeGeneration
            && phase == .ready && snapshot?.jobID == base.jobID && snapshot?.commitRequest == nil
            && artifact?.latestRevision == base.latestRevision && artifact?.latestHash == base.latestHash
            && artifactDraftSyncState == .clean && artifactDraft?.pendingSave == nil
            && artifactDraft?.documentJSON == base.documentJSON
            && artifactDraft?.tags == CardEditingTag.normalize(base.presentation.tags)
    }

    public func previewMainImage(instruction: String) async throws -> MergeImageCandidate {
        guard let text = MergeMainImageRequest.validatedInstruction(instruction) else {
            throw CoreMergeError.validation(code: "invalid_image_instruction")
        }
        guard !revisingImage, !isOperationInFlight, phase == .ready, isNetworkAvailable,
              shouldAcceptAsyncResult else { throw CoreMergeError.interrupted }
        revisingImage = true
        defer { revisingImage = false }
        let generation = draftLifetimeGeneration
        let base = try await flushArtifactDraft()
        guard isCurrentImageBase(base, generation: generation),
              let block = base.revisableMainImage?.id else { throw CoreMergeError.interrupted }
        let key = idempotencyKey()
        func request(_ candidate: String?) -> MergeMainImageRequest {
            MergeMainImageRequest(baseRevision: base.latestRevision, baseHash: base.latestHash, blockId: block,
                                  idemKey: key, instruction: text, action: candidate == nil ? "preview" : "accept",
                                  candidateId: candidate)
        }
        let response = try await service.reviseMainImage(jobID: base.jobID, actorID: actorID, request: request(nil))
        guard isCurrentImageBase(base, generation: generation) else { throw CoreMergeError.interrupted }
        guard case let .preview(id, bytes) = response, !id.isEmpty, !bytes.isEmpty else {
            throw CoreMergeError.decoding
        }
        return MergeImageCandidate(jobID: base.jobID, acceptance: request(id), image: bytes)
    }

    public func acceptMainImage(_ candidate: MergeImageCandidate) async throws {
        let generation = draftLifetimeGeneration
        let request = candidate.acceptance
        guard !revisingImage, !isOperationInFlight, isNetworkAvailable,
              let base = artifact, candidate.jobID == base.jobID,
              request.baseRevision == base.latestRevision, request.baseHash == base.latestHash,
              request.blockId == base.revisableMainImage?.id,
              isCurrentImageBase(base, generation: generation) else { throw CoreMergeError.interrupted }
        revisingImage = true
        defer { revisingImage = false }
        let response = try await service.reviseMainImage(jobID: base.jobID, actorID: actorID, request: request)
        guard isCurrentImageBase(base, generation: generation) else { throw CoreMergeError.interrupted }
        guard case let .accepted(id, revision, hash) = response, id == base.artifactID,
              revision == base.latestRevision + 1, !hash.isEmpty else { throw CoreMergeError.decoding }
        let latest = try await service.artifact(jobID: base.jobID)
        guard isCurrentImageBase(base, generation: generation),
              latest.jobID == base.jobID, latest.artifactID == id, latest.latestRevision == revision,
              latest.latestHash == hash, latest.presentation.tags == base.presentation.tags,
              latest.metadata["mainImageRevised"] == .bool(true) else {
            throw CoreMergeError.conflict(code: "ARTIFACT_REVISION_CONFLICT")
        }
        try await editorWorker.validateImageRevision(from: base.documentJSON, to: latest.documentJSON)
        let clean = try await editorWorker.cleanDraft(from: latest)
        guard isCurrentImageBase(base, generation: generation) else { throw CoreMergeError.interrupted }
        adoptServerArtifact(latest, clean: clean)
    }

    public func resolveArtifactConflict(
        _ resolution: MergeArtifactConflictResolution
    ) async {
        guard
            canRunRemoteWork,
            case .conflict = artifactDraftSyncState,
            let serverArtifact = conflictServerArtifact,
            let current = artifactDraft
        else {
            return
        }

        switch resolution {
        case .reloadServer:
            let generation = draftLifetimeGeneration
            guard let clean = try? await editorWorker.cleanDraft(from: serverArtifact),
                  shouldAcceptAsyncResult, generation == draftLifetimeGeneration,
                  artifactDraft == current, case .conflict = artifactDraftSyncState,
                  conflictServerArtifact?.artifactID == serverArtifact.artifactID,
                  conflictServerArtifact?.latestRevision == serverArtifact.latestRevision,
                  conflictServerArtifact?.latestHash == serverArtifact.latestHash else { return }
            adoptServerArtifact(serverArtifact, clean: clean)
        case .keepMine:
            let pending = MergePendingArtifactSave(
                idempotencyKey: idempotencyKey(),
                baseRevision: serverArtifact.latestRevision,
                baseDocumentHash: serverArtifact.latestHash,
                documentJSON: current.documentJSON,
                tags: current.tags
            )
            let rebased = MergeArtifactDraftSnapshot(
                baseRevision: serverArtifact.latestRevision,
                baseDocumentHash: serverArtifact.latestHash,
                documentJSON: current.documentJSON,
                tags: current.tags,
                rate: serverArtifact.presentation.rate,
                preservationManifest: current.preservationManifest,
                pendingSave: pending
            )
            artifact = serverArtifact
            conflictServerArtifact = nil
            pendingSaveWasAttempted = false
            artifactDraftSyncState = isNetworkAvailable
                ? .dirty
                : .unsynced(.offline)
            persistArtifactDraft(rebased, invalidatingCommitRequest: true)
            guard isNetworkAvailable else { return }
            do {
                _ = try await flushArtifactDraft()
            } catch {
                return
            }
        }
    }

    public func setNetworkAvailable(_ isAvailable: Bool) {
        guard canRunRemoteWork else { return }
        isNetworkAvailable = isAvailable

        guard let draft = artifactDraft,
              draft.pendingSave != nil else { return }
        if isAvailable {
            if let rejection = validationRejection(in: draft) {
                artifactDraftSyncState = .unsynced(
                    .validation(code: rejection.code)
                )
                return
            }
            if activeDraftSaveTask == nil {
                artifactDraftSyncState = .dirty
            }
            scheduleDraftSynchronization(afterDebounce: false)
        } else {
            draftDebounceTask?.cancel()
            draftDebounceTask = nil
            artifactDraftSyncState = .unsynced(.offline)
        }
    }

    public func commit() {
        guard
            canRunRemoteWork,
            !isOperationInFlight,
            phase == .ready,
            let job,
            job.status.canCommit,
            snapshot != nil
        else {
            return
        }

        artifactActionError = nil
        launch { store in
            await store.flushAndSubmitCommit(jobID: job.jobID)
        }
    }

    public func retryGeneration() {
        guard !isProcessingDenied, !isAwaitingOriginalResult else { return }
        let canReplaceMissingJob: Bool
        if case .paused(.notFound) = phase,
           notFoundResource == .jobStatus {
            canReplaceMissingJob = true
        } else {
            canReplaceMissingJob = false
        }
        guard
            canRunRemoteWork,
            !isOperationInFlight,
            let current = snapshot,
            current.lastStatus == .failed || canReplaceMissingJob
        else {
            return
        }

        let request = MergeCreateRequest(
            sources: current.createRequest.sources,
            capability: current.createRequest.capability,
            idempotencyKey: idempotencyKey(),
            context: current.createRequest.context
        )
        let replacement = MergeSessionSnapshot(
            actorID: current.actorID,
            anchorAssetID: current.anchorAssetID,
            anchorPreview: current.anchorPreview,
            createRequest: request,
            selectedCapability: nil,
            jobID: nil,
            lastStatus: nil,
            artifactID: nil,
            commitRequest: nil,
            committedAssetID: nil
        )
        snapshot = replacement
        persistence.save(replacement)
        selectedSources = request.sources
        recoveredOriginalImage = false
        resumedRunningJob = false
        job = nil
        artifact = nil
        artifactDraft = nil
        artifactDraftSyncState = .clean
        conflictServerArtifact = nil
        cancelDraftWork()
        artifactActionError = nil
        notFoundResource = nil
        titleOverride = ""
        phase = .creating
        launch { store in
            await store.submitCreate(request)
        }
    }

    public func suspend(reason: CoreMergeError? = nil) {
        guard canRunRemoteWork else { return }
        operationTask?.cancel()
        operationTask = nil
        isOperationInFlight = false
        if let reason, snapshot != nil, !isTerminalPresentation {
            phase = .paused(reason)
        }
    }

    public func resume() {
        guard
            canRunRemoteWork,
            snapshot != nil,
            !isOperationInFlight
        else {
            return
        }
        if requiresAIProcessingChoice && snapshot?.jobID == nil {
            phase = .paused(.interrupted)
            return
        }
        retry()
    }

    @available(*, deprecated, message: "Use suspend(reason:) for presentation suspension.")
    public func stop() {
        suspend(reason: .interrupted)
    }

    public func acknowledgeCompletion() {
        guard
            canRunRemoteWork,
            case .completed = phase,
            snapshot != nil
        else {
            return
        }
        persistence.remove(actorID: actorID)
        snapshot = nil
        artifactDraft = nil
        artifactDraftSyncState = .clean
        cancelDraftWork()
    }

    /// Freeze remote work without discarding the original store or its attempted
    /// idempotent request. Accepted editor events may still update this draft.
    func beginLocalEditorDrain() {
        guard !isLifetimeInvalidated, !isLocalEditorDraining else { return }
        isLocalEditorDraining = true
        isNetworkAvailable = false
        draftLifetimeGeneration += 1
        draftDebounceTask?.cancel()
        draftDebounceTask = nil
        activeDraftSaveTask?.cancel()
        activeDraftSaveTask = nil
        activeDraftSaveToken = nil
        // Do not call cancelDraftWork: an attempted key must keep its exact body.
        operationTask?.cancel()
        operationTask = nil
        isOperationInFlight = false
        if artifact != nil, !isTerminalPresentation { phase = .ready }
        if artifactDraft?.pendingSave != nil { artifactDraftSyncState = .unsynced(.offline) }
    }

    func invalidateLifetime() {
        guard !isLifetimeInvalidated else { return }
        isLifetimeInvalidated = true
        draftLifetimeGeneration += 1
        cancelDraftWork()
        operationTask?.cancel()
        operationTask = nil
        isOperationInFlight = false
    }

    private var isTerminalPresentation: Bool {
        switch phase {
        case .cancelled, .completed:
            return true
        default:
            return false
        }
    }

    private var canonicalJobIDForCancellation: String? {
        guard
            let snapshot,
            let jobID = snapshot.jobID,
            !jobID.isEmpty,
            notFoundResource != .jobStatus
        else {
            return nil
        }
        if let lastStatus = snapshot.lastStatus, !lastStatus.canCancel {
            return nil
        }

        switch phase {
        case .paused(.offline):
            return nil
        case .weaving, .loadingArtifact, .ready, .paused, .failed:
            return jobID
        default:
            return nil
        }
    }

    private var shouldAcceptAsyncResult: Bool {
        canRunRemoteWork && !Task.isCancelled
    }

    private func restore(_ restored: MergeSessionSnapshot) {
        snapshot = restored
        resumedRunningJob = restored.jobID != nil && restored.lastStatus?.isRunning == true
        artifactDraft = restored.artifactDraft
        if let draft = restored.artifactDraft,
           draft.pendingSave != nil {
            if let rejection = validationRejection(in: draft) {
                artifactDraftSyncState = .unsynced(
                    .validation(code: rejection.code)
                )
            } else {
                artifactDraftSyncState = isNetworkAvailable
                    ? .dirty
                    : .unsynced(.offline)
            }
            pendingSaveWasAttempted = true
        } else {
            artifactDraftSyncState = .clean
            pendingSaveWasAttempted = false
        }
        selectedSources = restored.createRequest.sources
        if let restoredAnchor = restored.createRequest.sources.first(
            where: { $0.assetID == restored.anchorAssetID }
        ) {
            anchor = restoredAnchor
        } else {
            anchor = MergeSource(
                assetID: restored.anchorAssetID,
                versionID: nil,
                preview: restored.anchorPreview
            )
        }
    }

    private func checkAvailability() async {
        do {
            let result = try await service.capabilities()
            guard shouldAcceptAsyncResult else { return }
            capabilities = result
            if isMergeAvailable {
                phase = .selection
            } else {
                phase = .failed(.unavailable(code: "merge_disabled"))
            }
        } catch {
            guard shouldAcceptAsyncResult else { return }
            notFoundResource = nil
            phase = .paused(coreError(from: error))
        }
    }

    private func submitCreate(_ request: MergeCreateRequest) async {
        do {
            let created = try await service.createJob(request)
            createResponseCount += 1
            guard shouldAcceptAsyncResult else { return }
            await driveLifecycle(from: created)
        } catch {
            guard shouldAcceptAsyncResult else { return }
            let mapped = coreError(from: error)
            if mapped == .validation(code: "MERGE_IMAGE_INPUTS_UNAVAILABLE"),
               job == nil,
               let current = snapshot,
               current.jobID == nil,
               current.createRequest == request {
                // This response proves that no job was accepted. Keeping its
                // pending request would revive it when leaving or reopening.
                if let retained = persistence.discardRejectedCreate(actorID: actorID, request: request) {
                    restore(retained)
                } else {
                    snapshot = nil
                }
            }
            notFoundResource = nil
            phase = .paused(mapped)
        }
    }

    private func reconcile(jobID: String) async {
        do {
            let current = try await fetchJob(id: jobID)
            guard shouldAcceptAsyncResult else {
                cancelledStatusResponseDiscardCount += 1
                return
            }
            await driveLifecycle(from: current)
        } catch {
            guard shouldAcceptAsyncResult else { return }
            let mapped = coreError(from: error)
            notFoundResource = mapped == .notFound ? .jobStatus : nil
            phase = .paused(mapped)
        }
    }

    private func submitCancel(jobID: String) async {
        do {
            let cancelled = try await service.cancel(jobID: jobID)
            guard shouldAcceptAsyncResult else { return }
            await driveLifecycle(from: cancelled)
        } catch {
            guard shouldAcceptAsyncResult else { return }
            do {
                let current = try await fetchJob(id: jobID)
                guard shouldAcceptAsyncResult else { return }
                await driveLifecycle(from: current)
            } catch {
                guard shouldAcceptAsyncResult else { return }
                let mapped = coreError(from: error)
                notFoundResource = mapped == .notFound ? .jobStatus : nil
                phase = .paused(mapped)
            }
        }
    }

    private func submitArtifactDiscard(jobID: String) async {
        do {
            let cancelled = try await service.cancel(jobID: jobID)
            guard shouldAcceptAsyncResult else { return }
            if cancelled.status == .cancelled {
                finishArtifactDiscard()
            } else {
                await driveLifecycle(from: cancelled)
            }
        } catch {
            guard shouldAcceptAsyncResult else { return }
            let discardError = coreError(from: error)
            do {
                let current = try await fetchJob(id: jobID)
                guard shouldAcceptAsyncResult else { return }
                await driveLifecycle(from: current)
                if phase == .ready {
                    artifactActionError = discardError
                }
            } catch {
                guard shouldAcceptAsyncResult else { return }
                notFoundResource = nil
                artifactActionError = discardError
                phase = .ready
            }
        }
    }

    private func finishArtifactDiscard() {
        draftLifetimeGeneration += 1
        cancelDraftWork()
        persistence.remove(actorID: actorID)
        snapshot = nil
        job = nil
        artifact = nil
        artifactDraft = nil
        artifactDraftSyncState = .clean
        conflictServerArtifact = nil
        artifactActionError = nil
        phase = .cancelled
    }

    private func enqueueDraftMutation(
        current: MergeArtifactDraftSnapshot,
        documentJSON: Data,
        tags: [String],
        preservationManifest: Data
    ) -> MergeArtifactDraftSnapshot {
        let pending: MergePendingArtifactSave
        let validationRejection: MergeArtifactDraftValidationRejection?
        if let existing = current.pendingSave,
           current.validationRejection?.idempotencyKey
                == existing.idempotencyKey {
            pendingSaveWasAttempted = false
            pending = MergePendingArtifactSave(
                idempotencyKey: idempotencyKey(),
                baseRevision: existing.baseRevision,
                baseDocumentHash: existing.baseDocumentHash,
                documentJSON: documentJSON,
                tags: tags
            )
            validationRejection = nil
        } else if let existing = current.pendingSave,
           !pendingSaveWasAttempted,
           activeDraftSaveTask == nil,
           conflictServerArtifact == nil {
            pending = MergePendingArtifactSave(
                idempotencyKey: existing.idempotencyKey,
                baseRevision: existing.baseRevision,
                baseDocumentHash: existing.baseDocumentHash,
                documentJSON: documentJSON,
                tags: tags
            )
            validationRejection = nil
        } else if let existing = current.pendingSave {
            pending = existing
            validationRejection = current.validationRejection
        } else {
            pendingSaveWasAttempted = false
            pending = MergePendingArtifactSave(
                idempotencyKey: idempotencyKey(),
                baseRevision: current.baseRevision,
                baseDocumentHash: current.baseDocumentHash,
                documentJSON: documentJSON,
                tags: tags
            )
            validationRejection = nil
        }

        switch artifactDraftSyncState {
        case .conflict:
            break
        case .unsynced where pendingSaveWasAttempted:
            break
        default:
            if !isNetworkAvailable {
                artifactDraftSyncState = .unsynced(.offline)
            } else if activeDraftSaveTask != nil {
                artifactDraftSyncState = .saving
            } else {
                artifactDraftSyncState = .dirty
            }
        }

        return MergeArtifactDraftSnapshot(
            baseRevision: current.baseRevision,
            baseDocumentHash: current.baseDocumentHash,
            documentJSON: documentJSON,
            tags: tags,
            rate: current.rate,
            preservationManifest: preservationManifest,
            pendingSave: pending,
            validationRejection: validationRejection
        )
    }

    private func persistArtifactDraft(
        _ draft: MergeArtifactDraftSnapshot,
        invalidatingCommitRequest: Bool = false
    ) {
        artifactDraft = draft
        guard var value = snapshot,
              value.jobID != nil else {
            return
        }
        value.artifactDraft = draft
        if invalidatingCommitRequest {
            value.commitRequest = nil
        }
        snapshot = value
        persistence.save(value)
    }

    private func scheduleDraftSynchronizationIfEligible() {
        guard case .dirty = artifactDraftSyncState else { return }
        scheduleDraftSynchronization(afterDebounce: true)
    }

    private func scheduleDraftSynchronization(afterDebounce: Bool) {
        guard
            canRunRemoteWork,
            isNetworkAvailable,
            let draft = artifactDraft,
            draft.pendingSave != nil,
            validationRejection(in: draft) == nil
        else {
            return
        }

        draftDebounceTask?.cancel()
        let generation = draftLifetimeGeneration
        draftDebounceTask = Task { [weak self] in
            guard let self else { return }
            do {
                if afterDebounce {
                    try await self.sleeper.sleep(
                        nanoseconds: Self.artifactDraftDebounceNanoseconds
                    )
                }
                try Task.checkCancellation()
                guard generation == self.draftLifetimeGeneration else { return }
                _ = try await self.synchronizeArtifactDraft()
            } catch {
                return
            }
        }
    }

    private func synchronizeArtifactDraft() async throws -> MergeArtifact {
        while true {
            guard canRunRemoteWork,
                  let jobID = snapshot?.jobID,
                  !jobID.isEmpty,
                  let currentArtifact = artifact,
                  let draft = artifactDraft else {
                throw CoreMergeError.interrupted
            }
            if case .conflict = artifactDraftSyncState {
                throw CoreMergeError.conflict(code: "artifact_draft_conflict")
            }
            guard let pending = draft.pendingSave else {
                return currentArtifact
            }
            if let rejection = validationRejection(in: draft) {
                artifactDraftSyncState = .unsynced(
                    .validation(code: rejection.code)
                )
                throw CoreMergeError.validation(code: rejection.code)
            }
            guard isNetworkAvailable else {
                artifactDraftSyncState = .unsynced(.offline)
                throw CoreMergeError.offline
            }

            let saved = try await executeDraftSave(
                jobID: jobID,
                pending: pending
            )
            guard artifactDraft?.pendingSave != nil else {
                return saved
            }
        }
    }

    private func executeDraftSave(
        jobID: String,
        pending: MergePendingArtifactSave
    ) async throws -> MergeArtifact {
        if let activeDraftSaveTask,
           let activeDraftSaveToken {
            defer { clearActiveDraftSave(ifMatching: activeDraftSaveToken) }
            return try await activeDraftSaveTask.value
        }

        pendingSaveWasAttempted = true
        artifactDraftSyncState = .saving
        let saveToken = UUID()
        let generation = draftLifetimeGeneration
        activeDraftSaveToken = saveToken
        let task = Task { @MainActor [weak self] () throws -> MergeArtifact in
            guard let self else { throw CoreMergeError.interrupted }
            return try await self.performDraftSave(
                jobID: jobID,
                pending: pending,
                saveToken: saveToken,
                generation: generation
            )
        }
        activeDraftSaveTask = task
        defer { clearActiveDraftSave(ifMatching: saveToken) }
        return try await task.value
    }

    private func clearActiveDraftSave(ifMatching saveToken: UUID) {
        guard activeDraftSaveToken == saveToken else { return }
        activeDraftSaveTask = nil
        activeDraftSaveToken = nil
    }

    private func performDraftSave(
        jobID: String,
        pending: MergePendingArtifactSave,
        saveToken: UUID,
        generation: Int
    ) async throws -> MergeArtifact {
        let request = MergeArtifactSaveRequest(
            baseRevision: pending.baseRevision,
            baseHash: pending.baseDocumentHash,
            idempotencyKey: pending.idempotencyKey,
            documentJSON: pending.documentJSON,
            tags: pending.tags
        )

        do {
            let result = try await service.saveArtifact(
                jobID: jobID,
                request: request
            )
            guard shouldAcceptDraftResult(
                jobID: jobID,
                pending: pending,
                saveToken: saveToken,
                generation: generation
            ) else {
                throw CoreMergeError.interrupted
            }
            return try applyDraftSaveResult(
                result,
                jobID: jobID,
                pending: pending
            )
        } catch {
            let mapped = coreError(from: error)
            guard shouldAcceptDraftResult(
                jobID: jobID,
                pending: pending,
                saveToken: saveToken,
                generation: generation
            ) else {
                throw CoreMergeError.interrupted
            }
            if case .conflict = mapped {
                return try await reconcileArtifactSaveConflict(
                    jobID: jobID,
                    pending: pending,
                    saveToken: saveToken,
                    generation: generation
                )
            }
            if case .validation(let code) = mapped {
                let hasCorrectedReplacement = recordValidationRejection(
                    pending: pending,
                    code: code
                )
                if hasCorrectedReplacement, let acknowledged = artifact {
                    return acknowledged
                }
            }
            artifactDraftSyncState = .unsynced(draftFailure(from: mapped))
            throw mapped
        }
    }

    private func applyDraftSaveResult(
        _ result: MergeArtifactSaveResult,
        jobID: String,
        pending: MergePendingArtifactSave
    ) throws -> MergeArtifact {
        guard let previousArtifact = artifact,
              previousArtifact.jobID == jobID,
              result.artifactID == previousArtifact.artifactID,
              result.revision > pending.baseRevision,
              !result.documentHash.isEmpty,
              !result.presentationHash.isEmpty,
              let current = artifactDraft,
              current.pendingSave == pending else {
            throw CoreMergeError.decoding
        }

        let acknowledged = MergeArtifact(
            artifactID: result.artifactID,
            jobID: jobID,
            capabilityID: previousArtifact.capabilityID,
            outputKind: previousArtifact.outputKind,
            document: previousArtifact.document,
            fragments: previousArtifact.fragments,
            metadata: previousArtifact.metadata,
            latestRevision: result.revision,
            latestHash: result.documentHash,
            documentJSON: pending.documentJSON,
            presentationHash: result.presentationHash,
            presentation: result.presentation
        )
        artifact = acknowledged

        let hasNewerMutation = current.documentJSON != pending.documentJSON
            || current.tags != pending.tags
        let nextTags = hasNewerMutation
            ? current.tags
            : CardEditingTag.normalize(result.presentation.tags)
        let nextPending: MergePendingArtifactSave?
        if hasNewerMutation {
            nextPending = MergePendingArtifactSave(
                idempotencyKey: idempotencyKey(),
                baseRevision: result.revision,
                baseDocumentHash: result.documentHash,
                documentJSON: current.documentJSON,
                tags: current.tags
            )
            pendingSaveWasAttempted = false
        } else {
            nextPending = nil
            pendingSaveWasAttempted = false
        }
        let updated = MergeArtifactDraftSnapshot(
            baseRevision: result.revision,
            baseDocumentHash: result.documentHash,
            documentJSON: current.documentJSON,
            tags: nextTags,
            rate: result.presentation.rate,
            preservationManifest: current.preservationManifest,
            pendingSave: nextPending
        )
        conflictServerArtifact = nil
        artifactDraftSyncState = nextPending == nil ? .clean : .dirty
        persistArtifactDraft(updated)
        return acknowledged
    }

    private func reconcileArtifactSaveConflict(
        jobID: String,
        pending: MergePendingArtifactSave,
        saveToken: UUID,
        generation: Int
    ) async throws -> MergeArtifact {
        do {
            let latest = try await service.artifact(jobID: jobID)
            guard latest.jobID == jobID,
                  shouldAcceptDraftResult(
                    jobID: jobID,
                    pending: pending,
                    saveToken: saveToken,
                    generation: generation
                  ) else {
                throw CoreMergeError.interrupted
            }
            try requireUnchangedDraftForAdoption(latest)
            let clean = try await editorWorker.cleanDraft(from: latest)
            guard shouldAcceptDraftResult(jobID: jobID, pending: pending,
                saveToken: saveToken, generation: generation) else { throw CoreMergeError.interrupted }
            // The store stays editable during preparation. Recheck after the
            // worker returns; a body/tag accepted in that interval wins.
            try requireUnchangedDraftForAdoption(latest)
            adoptServerArtifact(latest, clean: clean)
            return latest
        } catch {
            let mapped = coreError(from: error)
            guard shouldAcceptDraftResult(
                jobID: jobID,
                pending: pending,
                saveToken: saveToken,
                generation: generation
            ) else {
                throw CoreMergeError.interrupted
            }
            if case .conflict = artifactDraftSyncState {
                throw mapped
            }
            artifactDraftSyncState = .unsynced(draftFailure(from: mapped))
            throw mapped
        }
    }

    private func requireUnchangedDraftForAdoption(_ latest: MergeArtifact) throws {
        if let draft = artifactDraft, let acknowledged = artifact,
           draft.documentJSON == acknowledged.documentJSON,
           draft.tags == CardEditingTag.normalize(acknowledged.presentation.tags) { return }
        conflictServerArtifact = latest
        artifactDraftSyncState = .conflict(.init(serverRevision: latest.latestRevision,
            serverDocumentHash: latest.latestHash))
        throw CoreMergeError.conflict(code: "artifact_draft_conflict")
    }

    private func adoptServerArtifact(_ serverArtifact: MergeArtifact, clean: MergeArtifactDraftSnapshot) {
        artifact = serverArtifact
        conflictServerArtifact = nil
        pendingSaveWasAttempted = false
        artifactDraftSyncState = .clean
        persistArtifactDraft(clean, invalidatingCommitRequest: true)
    }

    private func shouldAcceptDraftResult(
        jobID: String,
        pending: MergePendingArtifactSave,
        saveToken: UUID,
        generation: Int
    ) -> Bool {
        canRunRemoteWork
            && !Task.isCancelled
            && generation == draftLifetimeGeneration
            && activeDraftSaveToken == saveToken
            && snapshot?.jobID == jobID
            && artifactDraft?.pendingSave == pending
    }

    private func validationRejection(
        in draft: MergeArtifactDraftSnapshot
    ) -> MergeArtifactDraftValidationRejection? {
        guard
            let pending = draft.pendingSave,
            let rejection = draft.validationRejection,
            rejection.idempotencyKey == pending.idempotencyKey
        else {
            return nil
        }
        return rejection
    }

    private func recordValidationRejection(
        pending: MergePendingArtifactSave,
        code: String?
    ) -> Bool {
        guard let current = artifactDraft,
              current.pendingSave == pending else { return false }
        let rejected = MergeArtifactDraftSnapshot(
            baseRevision: current.baseRevision,
            baseDocumentHash: current.baseDocumentHash,
            documentJSON: current.documentJSON,
            tags: current.tags,
            rate: current.rate,
            preservationManifest: current.preservationManifest,
            pendingSave: pending,
            validationRejection: MergeArtifactDraftValidationRejection(
                idempotencyKey: pending.idempotencyKey,
                code: code
            )
        )
        if let replacement = correctedReplacement(for: rejected) {
            pendingSaveWasAttempted = false
            artifactDraftSyncState = isNetworkAvailable
                ? .dirty
                : .unsynced(.offline)
            persistArtifactDraft(replacement)
            return true
        }
        persistArtifactDraft(rejected)
        return false
    }

    private func correctedReplacement(
        for draft: MergeArtifactDraftSnapshot
    ) -> MergeArtifactDraftSnapshot? {
        guard
            let pending = draft.pendingSave,
            validationRejection(in: draft) != nil,
            draft.documentJSON != pending.documentJSON
                || draft.tags != pending.tags
        else {
            return nil
        }
        return MergeArtifactDraftSnapshot(
            baseRevision: draft.baseRevision,
            baseDocumentHash: draft.baseDocumentHash,
            documentJSON: draft.documentJSON,
            tags: draft.tags,
            rate: draft.rate,
            preservationManifest: draft.preservationManifest,
            pendingSave: MergePendingArtifactSave(
                idempotencyKey: idempotencyKey(),
                baseRevision: pending.baseRevision,
                baseDocumentHash: pending.baseDocumentHash,
                documentJSON: draft.documentJSON,
                tags: draft.tags
            )
        )
    }

    private func draftFailure(from error: CoreMergeError) -> MergeDraftFailure {
        switch error {
        case .offline:
            return .offline
        case .timeout:
            return .timeout
        case .unavailable(let code):
            return .unavailable(code: code)
        case .validation(let code):
            return .validation(code: code)
        case .server(let code):
            return .server(code: code)
        case .unauthorized:
            return .unknown(code: "unauthorized")
        case .forbidden:
            return .unknown(code: "forbidden")
        case .notFound:
            return .unknown(code: "not_found")
        case .conflict(let code):
            return .unknown(code: code)
        case .interrupted:
            return .unknown(code: "interrupted")
        case .artifactNotReady:
            return .unknown(code: "artifact_not_ready")
        case .cancelled:
            return .unknown(code: "cancelled")
        case .decoding:
            return .validation(code: "invalid_artifact_save_response")
        case .unknown(let code):
            return .unknown(code: code)
        }
    }

    private func cancelDraftWork() {
        draftDebounceTask?.cancel()
        draftDebounceTask = nil
        activeDraftSaveTask?.cancel()
        activeDraftSaveTask = nil
        activeDraftSaveToken = nil
        pendingSaveWasAttempted = false
    }

    private func flushAndSubmitCommit(jobID: String) async {
        do {
            let savedArtifact: MergeArtifact
            while true {
                let candidate = try await flushArtifactDraft()
                guard shouldAcceptAsyncResult,
                      snapshot?.jobID == jobID else {
                    return
                }
                guard artifactDraft?.pendingSave == nil,
                      artifactDraftSyncState == .clean,
                      artifact?.latestRevision == candidate.latestRevision,
                      artifact?.latestHash == candidate.latestHash else {
                    continue
                }
                savedArtifact = candidate
                break
            }
            guard var value = snapshot,
                  value.jobID == jobID else { return }

            let request: MergeCommitRequest
            if let existing = value.commitRequest {
                switch (existing.revision, existing.artifactHash) {
                case (.some, .some):
                    request = existing
                case (nil, nil):
                    request = MergeCommitRequest(
                        idempotencyKey: existing.idempotencyKey,
                        revision: savedArtifact.latestRevision,
                        artifactHash: savedArtifact.latestHash,
                        target: existing.target
                    )
                default:
                    throw CoreMergeError.decoding
                }
            } else {
                request = MergeCommitRequest(
                    idempotencyKey: idempotencyKey(),
                    revision: savedArtifact.latestRevision,
                    artifactHash: savedArtifact.latestHash,
                    target: .newCard(spaceID: nil, titleOverride: nil)
                )
            }
            value.commitRequest = request
            snapshot = value
            persistence.save(value)
            phase = .committing
            await submitCommit(
                jobID: jobID,
                request: request,
                reconcileConflict: true
            )
        } catch {
            guard shouldAcceptAsyncResult else { return }
            artifactActionError = coreError(from: error)
            phase = .ready
        }
    }

    private func submitRecoveredCommit(
        jobID: String,
        request: MergeCommitRequest,
        reconcileConflict: Bool
    ) async {
        do {
            switch (request.revision, request.artifactHash) {
            case (.some, .some):
                await submitCommit(
                    jobID: jobID,
                    request: request,
                    reconcileConflict: reconcileConflict
                )
                return
            case (nil, nil):
                break
            default:
                throw CoreMergeError.decoding
            }

            let selectedArtifact: MergeArtifact
            if let artifact, artifact.jobID == jobID {
                selectedArtifact = artifact
            } else {
                selectedArtifact = try await service.artifact(jobID: jobID)
            }
            guard shouldAcceptAsyncResult,
                  selectedArtifact.jobID == jobID,
                  !selectedArtifact.latestHash.isEmpty,
                  var value = snapshot,
                  value.jobID == jobID else {
                throw CoreMergeError.decoding
            }
            let migrated = MergeCommitRequest(
                idempotencyKey: request.idempotencyKey,
                revision: selectedArtifact.latestRevision,
                artifactHash: selectedArtifact.latestHash,
                target: request.target
            )
            artifact = selectedArtifact
            value.commitRequest = migrated
            snapshot = value
            persistence.save(value)
            await submitCommit(
                jobID: jobID,
                request: migrated,
                reconcileConflict: reconcileConflict
            )
        } catch {
            guard shouldAcceptAsyncResult else { return }
            let mapped = coreError(from: error)
            if artifact != nil {
                artifactActionError = mapped
                phase = .ready
            } else {
                notFoundResource = mapped == .notFound ? .artifact : nil
                phase = .paused(mapped)
            }
        }
    }

    private func submitCommit(
        jobID: String,
        request: MergeCommitRequest,
        reconcileConflict: Bool
    ) async {
        guard !jobID.isEmpty else {
            phase = .failed(.decoding)
            return
        }

        do {
            let result = try await service.commit(
                jobID: jobID,
                request: request
            )
            guard shouldAcceptAsyncResult else { return }
            recordCommitResult(result)
        } catch {
            guard shouldAcceptAsyncResult else { return }
            let mapped = coreError(from: error)
            if case .conflict = mapped, reconcileConflict {
                await reconcile(jobID: jobID)
            } else {
                if artifact != nil {
                    artifactActionError = mapped
                    phase = .ready
                } else {
                    notFoundResource = nil
                    phase = .paused(mapped)
                }
            }
        }
    }

    private func driveLifecycle(from initialJob: MergeJob) async {
        var current = initialJob
        var pollCount = 0

        while shouldAcceptAsyncResult {
            record(current)

            switch current.status {
            case .created, .snapshotReady, .planned, .generating:
                phase = .weaving(current.status)
            case .committing:
                phase = .committing
            case .artifactReady:
                await loadArtifact(jobID: current.jobID)
                return
            case .committedCard:
                if let committedAssetID = snapshot?.committedAssetID {
                    completeCommittedNote(committedAssetID)
                } else if let commitRequest = snapshot?.commitRequest {
                    await submitRecoveredCommit(
                        jobID: current.jobID,
                        request: commitRequest,
                        reconcileConflict: false
                    )
                } else {
                    notFoundResource = nil
                    phase = .paused(.decoding)
                }
                return
            case .committedBlock:
                phase = .completed(assetID: nil)
                return
            case .failed:
                notFoundResource = nil
                phase = .failed(.server(code: current.errorCode))
                return
            case .cancelled:
                persistence.remove(actorID: actorID)
                snapshot = nil
                phase = .cancelled
                return
            case .unknown(let value):
                notFoundResource = nil
                phase = .paused(.unknown(code: value))
                return
            }

            guard pollCount < maxPollAttempts else {
                notFoundResource = nil
                phase = .paused(.timeout)
                return
            }

            do {
                try await sleeper.sleep(
                    nanoseconds: pollDelay(at: pollCount)
                )
                try Task.checkCancellation()
                current = try await fetchJob(id: current.jobID)
                pollCount += 1
            } catch is CancellationError {
                return
            } catch {
                guard shouldAcceptAsyncResult else { return }
                let mapped = coreError(from: error)
                notFoundResource = mapped == .notFound ? .jobStatus : nil
                phase = .paused(mapped)
                return
            }
        }
    }

    private func loadArtifact(jobID: String) async {
        phase = .loadingArtifact
        let generation = draftLifetimeGeneration
        do {
            let loaded = try await service.artifact(jobID: jobID)
            guard shouldAcceptAsyncResult else { return }
            guard loaded.jobID == jobID else {
                notFoundResource = nil
                phase = .failed(.decoding)
                return
            }
            let restoredDraft = snapshot?.artifactDraft
            let canRestore = restoredDraft.map {
                $0.pendingSave != nil || ($0.baseRevision == loaded.latestRevision && $0.baseDocumentHash == loaded.latestHash)
            } ?? false
            let clean = canRestore ? nil : try await editorWorker.cleanDraft(from: loaded)
            guard shouldAcceptAsyncResult, generation == draftLifetimeGeneration,
                  snapshot?.jobID == jobID else { return }
            artifact = loaded
            if resumedRunningJob && loaded.document.blocks.contains(where: { $0.type == "image" }) {
                recoveredOriginalImage = true
            }
            resumedRunningJob = false
            artifactActionError = nil
            // Merge vNext documents are titleless and the wire commit seals only
            // the artifact revision/hash. Do not revive legacy title overrides.
            titleOverride = ""
            if var value = snapshot {
                value.artifactID = loaded.artifactID
                let restoredDraft = value.artifactDraft
                if let restoredDraft,
                   restoredDraft.pendingSave != nil {
                    if let replacement = correctedReplacement(
                        for: restoredDraft
                    ) {
                        artifactDraft = replacement
                        pendingSaveWasAttempted = false
                        artifactDraftSyncState = isNetworkAvailable
                            ? .dirty
                            : .unsynced(.offline)
                    } else if let rejection = validationRejection(
                        in: restoredDraft
                    ) {
                        artifactDraft = restoredDraft
                        pendingSaveWasAttempted = true
                        artifactDraftSyncState = .unsynced(
                            .validation(code: rejection.code)
                        )
                    } else {
                        artifactDraft = restoredDraft
                        pendingSaveWasAttempted = true
                        artifactDraftSyncState = isNetworkAvailable
                            ? .dirty
                            : .unsynced(.offline)
                    }
                } else if let restoredDraft,
                          restoredDraft.baseRevision == loaded.latestRevision,
                          restoredDraft.baseDocumentHash == loaded.latestHash {
                    artifactDraft = restoredDraft
                    pendingSaveWasAttempted = false
                    artifactDraftSyncState = .clean
                } else {
                    artifactDraft = clean
                    pendingSaveWasAttempted = false
                    artifactDraftSyncState = .clean
                }
                value.artifactDraft = artifactDraft
                snapshot = value
                persistence.save(value)
            }
            phase = .ready
            if let draft = artifactDraft,
               draft.pendingSave != nil,
               validationRejection(in: draft) == nil,
               isNetworkAvailable {
                scheduleDraftSynchronization(afterDebounce: false)
            }
        } catch {
            guard shouldAcceptAsyncResult else { return }
            let mapped = coreError(from: error)
            notFoundResource = mapped == .notFound ? .artifact : nil
            phase = mapped == .decoding
                ? .failed(mapped)
                : .paused(mapped)
        }
    }

    private func recordCommitResult(_ result: MergeCommitResult) {
        guard
            result.targetType == "new_card",
            let assetID = result.assetID,
            !assetID.isEmpty,
            var value = snapshot
        else {
            let error = CoreMergeError.server(
                code: result.errorCode ?? "commit_result_incomplete"
            )
            if artifact != nil {
                artifactActionError = error
                phase = .ready
            } else {
                notFoundResource = nil
                phase = .paused(error)
            }
            return
        }

        value.committedAssetID = assetID
        value.lastStatus = .committedCard
        snapshot = value
        persistence.save(value)
        completeCommittedNote(assetID)
    }

    private func completeCommittedNote(_ assetID: String) {
        do {
            try queueCommittedNote(actorID, assetID)
            phase = .completed(assetID: assetID)
        } catch {
            // Keep the receipt. Retry or relaunch only repeats the local handoff.
            phase = .paused(.unavailable(code: "local_note_unavailable"))
        }
    }

    private func record(_ current: MergeJob) {
        notFoundResource = nil
        job = current
        guard var value = snapshot else { return }
        value.jobID = current.jobID
        value.lastStatus = current.status
        // Retain only recognized recovery states, never arbitrary server text.
        if value.lastErrorCode == "IMAGE_RESULT_UNCONFIRMED", current.status != .failed {
            recoveredOriginalImage = true
        }
        value.lastErrorCode = Self.awaitingReceipt(current.status, current.errorCode)
            || (current.status == .failed && (current.errorCode == "AI_PROCESSING_DENIED"
                || current.errorCode == "MEDIA_UNDERSTANDING_UNAVAILABLE"))
            ? current.errorCode : nil
        value.pendingMedia = value.lastErrorCode == "MEDIA_UNDERSTANDING_UNAVAILABLE"
            && MergeJob.imagePosition(current.pendingMedia) != nil ? current.pendingMedia : nil
        value.selectedCapability = current.selectedCapability
        value.artifactID = current.artifactID ?? value.artifactID
        snapshot = value
        persistence.save(value)
    }

    private func pollDelay(at index: Int) -> UInt64 {
        guard !pollDelaysNanoseconds.isEmpty else { return 0 }
        let delay = pollDelaysNanoseconds[
            min(index, pollDelaysNanoseconds.count - 1)
        ]
        return pollDelayJitter(delay)
    }

    private func fetchJob(id: String) async throws -> MergeJob {
        let result: MergeJob
        guard let pollingGate else {
            result = try await service.job(id: id)
            statusResponseCount += 1
            return result
        }
        result = try await pollingGate.perform { [service] in
            try await service.job(id: id)
        }
        statusResponseCount += 1
        return result
    }

    private func coreError(from error: Error) -> CoreMergeError {
        if let error = error as? CoreMergeError {
            return error
        }
        if error is CancellationError {
            return .interrupted
        }
        return .unknown(code: nil)
    }

    private func launch(
        _ operation: @escaping @MainActor (MergeSessionStore) async -> Void
    ) {
        guard canRunRemoteWork else { return }
        operationTask?.cancel()
        isOperationInFlight = true
        operationTask = Task { [weak self] in
            guard let self, self.canRunRemoteWork else { return }
            await operation(self)
            if self.shouldAcceptAsyncResult {
                self.isOperationInFlight = false
            }
        }
    }
}
