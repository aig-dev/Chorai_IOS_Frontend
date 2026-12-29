import Combine
import Foundation

@MainActor
public final class OnboardingGuideStore: ObservableObject {
    public static let canonicalFlowVersion = 2

    public static func supports(_ version: Int?) -> Bool {
        version == 1 || version == 2
    }

    @Published public private(set) var phase: OnboardingGuidePhase = .idle
    @Published public private(set) var session: OnboardingGuideSession?
    @Published public private(set) var isSending = false
    @Published public private(set) var lastError: OnboardingGuideError?

    public var canRetryGuideRequest: Bool {
        guard phase == .active, !isSending, let lastError else { return false }
        // A rejected response needs a corrected action. Automatic completion
        // has no user input, so retrying it cannot replay a rejected action.
        return lastError != .rejected || session?.state == State.buildIgnite
    }

    public var shouldGuideLibraryCreation: Bool {
        phase == .active && session?.state == State.elicitSignal
    }

    public var guideScene: OnboardingGuideScene? {
        guard phase == .active else {
            return nil
        }
        return session?.scene
    }

    public var contextualTipState: String? {
        guard phase == .active,
              Self.supports(session?.flowVersion) else {
            return nil
        }
        return session?.state
    }

    private enum State {
        static let elicitSignal = "elicit_signal"
        static let deepenSignal = "deepen_signal"
        static let curatorIntro = "product_curator_intro"
        static let exploreCard = "product_explore_card"
        static let sparkIntro = "product_spark_intro"
        static let sparkResults = "product_spark_results"
        static let saveMaterial = "product_save_material"
        static let mergeIntro = "product_merge_intro"
        static let mergePreview = "product_merge_preview"
        static let libraryIntro = "product_library_intro"
        static let buildIgnite = "build_ignite"

        static let order: [String] = [
            elicitSignal,
            deepenSignal,
            curatorIntro,
            exploreCard,
            sparkIntro,
            sparkResults,
            saveMaterial,
            mergeIntro,
            mergePreview,
            libraryIntro,
            buildIgnite
        ]
    }

    private let service: OnboardingGuideServing
    private let persistence: OnboardingGuidePersisting
    private var actorID: String?
    private var pendingEvidence: [OnboardingGuideEvidence] = []
    private var registrationInterests: [String]?
    private var inFlightActivations: [String] = []
    private var cancellables = Set<AnyCancellable>()
    private var loadGeneration = UUID()
    private var mayRefreshConflict = true

    public init(
        service: OnboardingGuideServing,
        persistence: OnboardingGuidePersisting
    ) {
        self.service = service
        self.persistence = persistence
    }

    public func load(actorID: String) {
        load(actorID: actorID, mayRefreshConflict: true)
    }

    private func load(actorID: String, mayRefreshConflict: Bool) {
        self.mayRefreshConflict = mayRefreshConflict
        let trimmedActorID = actorID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedActorID.isEmpty else {
            reset()
            return
        }

        cancellables.removeAll()
        loadGeneration = UUID()
        let generation = loadGeneration
        // A delayed status retry must not lose the registration result. Never
        // forward it to a different actor or a replacement active session.
        if self.actorID != trimmedActorID || session != nil { registrationInterests = nil }
        self.actorID = trimmedActorID
        inFlightActivations = []
        session = nil
        pendingEvidence = []
        phase = .loading
        isSending = false
        lastError = nil

        service.status()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] completion in
                guard let self,
                      self.loadGeneration == generation,
                      case .failure(let error) = completion else {
                    return
                }
                self.failLoad(error)
            } receiveValue: { [weak self] status in
                guard let self, self.loadGeneration == generation else { return }
                if status.completed || !status.needsOnboarding {
                    self.registrationInterests = nil
                    if let latest = status.latestSessionID {
                        self.persistence.clear(actorID: trimmedActorID, sessionID: latest)
                    }
                    self.phase = status.status == "skipped" ? .skipped : .completed
                } else if status.activeSessionID?.isEmpty == false {
                    self.loadCurrent(generation: generation)
                } else {
                    self.startCanonical(generation: generation)
                }
            }
            .store(in: &cancellables)
    }

    public func receive(_ evidence: OnboardingGuideEvidence) {
        guard phase == .active, let session else { return }
        switch evidence {
        case .sceneResponse, .skipSession:
            return
        default:
            break
        }
        if session.flowVersion == 2 {
            if case .choice(let id)? = responseInput(for: evidence), id.hasPrefix("activation:") {
                activate(String(id.dropFirst("activation:".count)))
            }
        } else if let bounded = Self.bounded(evidence) {
            enqueue(bounded)
        }
    }

    public func activate(_ event: String) {
        guard phase == .active, let session, session.flowVersion == 2 else { return }
        if isSending {
            // A menu can open Merge before the menu response arrives. Re-check
            // the next scene's own completion condition before sending anything.
            if !session.scene.acceptsActivation(event), !inFlightActivations.contains(event) {
                inFlightActivations.append(event)
            }
            return
        }
        guard session.scene.acceptsActivation(event) else { return }
        enqueue(.sceneResponse(state: session.state, choiceID: "activation:" + event))
    }

    public func choose(_ id: String) {
        guard let session, session.flowVersion == 2,
              session.scene.choices.contains(where: { $0.id == id }) else { return }
        enqueue(.sceneResponse(state: session.state, choiceID: id))
    }

    public func useRegistrationInterests(_ domains: [String], actorID: String) {
        guard self.actorID == actorID else { return }
        if phase == .loading || phase == .unavailable || contextualTipState == "opening_statement" {
            registrationInterests = domains
        } else if contextualTipState == "opening_domains", pendingEvidence.isEmpty {
            submitInterests(domains)
        }
    }

    public func submitInterests(_ domains: [String]) {
        guard let session, session.flowVersion == 2, session.state == "opening_domains" else { return }
        // The profile has already been saved independently. Only the first
        // three labels are guide context. The protocol uses commas as separators.
        var selected: [String] = []
        for raw in domains.prefix(3) {
            let domain = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !domain.isEmpty, domain.unicodeScalars.count <= 128,
                  !domain.contains(","), !selected.contains(domain) else {
                continue
            }
            selected.append(domain)
        }
        let choice = selected.isEmpty ? nil : "domains:" + selected.joined(separator: ",")
        enqueue(.sceneResponse(state: session.state, choiceID: choice))
    }

    // The note itself is already saved. Only its guide excerpt is sent or queued.
    private static func bounded(_ evidence: OnboardingGuideEvidence) -> OnboardingGuideEvidence? {
        guard case .noteCreated(let id, let content) = evidence else { return evidence }
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return .noteCreated(cardID: id, content: String(text.unicodeScalars.prefix(2_000)))
    }

    private func enqueue(_ evidence: OnboardingGuideEvidence) {
        guard phase == .active,
              let actorID,
              let session,
              Self.supports(session.flowVersion) else {
            return
        }

        if session.flowVersion == 2 {
            guard !isSending else { return }
            pendingEvidence = []
        }
        guard shouldQueue(evidence, for: session.state),
              !pendingEvidence.contains(evidence) else {
            return
        }
        pendingEvidence.append(evidence)
        mayRefreshConflict = true
        persistPending(actorID: actorID, sessionID: session.sessionID)
        reconcileEvidence()
    }

    public func retryPendingEvidence() {
        guard !isSending else { return }
        mayRefreshConflict = true
        lastError = nil
        if phase == .unavailable, let actorID {
            load(actorID: actorID)
        } else {
            reconcileEvidence()
        }
    }

    public func skip() {
        guard phase == .active,
              let actorID,
              let session else {
            return
        }

        cancellables.removeAll()
        loadGeneration = UUID()
        let generation = loadGeneration
        phase = .skipped
        registrationInterests = nil
        inFlightActivations = []
        pendingEvidence = [.skipSession]
        persistPending(actorID: actorID, sessionID: session.sessionID)
        isSending = true
        lastError = nil
        service.skip(sessionID: session.sessionID)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] completion in
                guard let self, self.loadGeneration == generation else { return }
                self.isSending = false
                if case .failure(let error) = completion {
                    if error == .stale {
                        // Keep the local exit. A newer session belongs to a
                        // separate start and must not be opened or skipped here.
                        self.clearPersistence(for: session)
                    } else {
                        self.lastError = error
                    }
                }
            } receiveValue: { [weak self] skipped in
                guard let self, self.loadGeneration == generation else { return }
                self.session = skipped
                self.phase = .skipped
                self.pendingEvidence = []
                self.persistence.clear(
                    actorID: actorID,
                    sessionID: session.sessionID
                )
                self.lastError = nil
            }
            .store(in: &cancellables)
    }

    public func reset() {
        cancellables.removeAll()
        loadGeneration = UUID()
        actorID = nil
        registrationInterests = nil
        inFlightActivations = []
        pendingEvidence = []
        phase = .idle
        session = nil
        isSending = false
        lastError = nil
    }

    private func loadCurrent(generation: UUID) {
        service.current()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] completion in
                guard let self,
                      self.loadGeneration == generation,
                      case .failure(let error) = completion else {
                    return
                }
                self.failLoad(error)
            } receiveValue: { [weak self] session in
                guard let self, self.loadGeneration == generation else { return }
                self.accept(session, reloadEvidence: true)
            }
            .store(in: &cancellables)
    }

    private func startCanonical(generation: UUID) {
        service.start(flowVersion: Self.canonicalFlowVersion)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] completion in
                guard let self,
                      self.loadGeneration == generation,
                      case .failure(let error) = completion else {
                    return
                }
                self.failLoad(error)
            } receiveValue: { [weak self] session in
                guard let self, self.loadGeneration == generation else { return }
                self.accept(session, reloadEvidence: true)
            }
            .store(in: &cancellables)
    }

    private func accept(
        _ canonicalSession: OnboardingGuideSession,
        reloadEvidence: Bool
    ) {
        session = canonicalSession
        lastError = nil

        switch canonicalSession.status {
        case "completed":
            registrationInterests = nil
            phase = .completed
            clearPersistence(for: canonicalSession)
        case "skipped":
            registrationInterests = nil
            phase = .skipped
            clearPersistence(for: canonicalSession)
        default:
            guard Self.supports(canonicalSession.flowVersion) else {
                pendingEvidence = []
                phase = .deferred(flowVersion: canonicalSession.flowVersion)
                return
            }
            phase = .active
            if reloadEvidence, let actorID {
                pendingEvidence = persistence.pendingEvidence(
                    actorID: actorID,
                    sessionID: canonicalSession.sessionID
                ).compactMap { Self.bounded($0) }
                if pendingEvidence.contains(.skipSession) {
                    skip()
                    return
                }
            }
            prunePastEvidence(currentState: canonicalSession.state)
            if canonicalSession.flowVersion == 2, canonicalSession.state == "opening_domains",
               let domains = registrationInterests, pendingEvidence.isEmpty {
                registrationInterests = nil
                submitInterests(domains)
                return
            }
            if canonicalSession.state != "opening_statement" { registrationInterests = nil }
            if canonicalSession.flowVersion == 2, pendingEvidence.isEmpty,
               let index = inFlightActivations.firstIndex(where: canonicalSession.scene.acceptsActivation) {
                let event = inFlightActivations[index]
                inFlightActivations.removeFirst(index + 1)
                activate(event)
                return
            }
            inFlightActivations = []
            reconcileEvidence()
        }
    }

    private func reconcileEvidence() {
        guard phase == .active,
              !isSending,
              let actorID,
              let session else {
            return
        }

        if session.state == State.buildIgnite {
            complete(session: session, actorID: actorID)
            return
        }

        guard let index = pendingEvidence.firstIndex(
            where: { evidenceMatches($0, state: session.state) }
        ) else {
            return
        }

        let evidence = pendingEvidence[index]
        guard let input = responseInput(for: evidence) else { return }
        isSending = true
        lastError = nil
        let generation = loadGeneration
        service.respond(sessionID: session.sessionID, expectedState: session.state, input: input)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] completion in
                guard let self, self.loadGeneration == generation,
                      case .failure(let error) = completion else {
                    return
                }
                self.isSending = false
                self.lastError = error
                if error == .rejected {
                    self.inFlightActivations = []
                    self.pendingEvidence.removeAll { $0 == evidence }
                    self.persistPending(actorID: actorID, sessionID: session.sessionID)
                } else if error == .stale {
                    self.recoverStale(session, actorID: actorID)
                }
            } receiveValue: { [weak self] next in
                guard let self, self.loadGeneration == generation else { return }
                if next.sessionID != session.sessionID {
                    self.recoverStale(session, actorID: actorID)
                    return
                }
                self.pendingEvidence.removeAll { $0 == evidence }
                self.persistPending(actorID: actorID, sessionID: session.sessionID)
                self.isSending = false
                self.accept(next, reloadEvidence: false)
            }
            .store(in: &cancellables)
    }

    private func complete(
        session: OnboardingGuideSession,
        actorID: String
    ) {
        isSending = true
        lastError = nil
        let generation = loadGeneration
        service.complete(sessionID: session.sessionID)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] completion in
                guard let self, self.loadGeneration == generation else { return }
                self.isSending = false
                if case .failure(let error) = completion {
                    self.lastError = error
                    if error == .stale { self.recoverStale(session, actorID: actorID) }
                }
            } receiveValue: { [weak self] completed in
                guard let self, self.loadGeneration == generation else { return }
                self.session = completed
                self.phase = .completed
                self.pendingEvidence = []
                self.persistence.clear(
                    actorID: actorID,
                    sessionID: session.sessionID
                )
                self.lastError = nil
            }
            .store(in: &cancellables)
    }

    private func shouldQueue(
        _ evidence: OnboardingGuideEvidence,
        for currentState: String
    ) -> Bool {
        if case .noteCreated = evidence {
            return currentState == State.elicitSignal
        }
        if case .libraryViewed = evidence {
            return currentState == State.libraryIntro
        }
        guard let expected = expectedState(for: evidence),
              let currentIndex = State.order.firstIndex(of: currentState),
              let expectedIndex = State.order.firstIndex(of: expected) else {
            return evidenceMatches(evidence, state: currentState)
        }
        return expectedIndex >= currentIndex
    }

    private func prunePastEvidence(currentState: String) {
        if let session, session.flowVersion == 2, let actorID {
            pendingEvidence.removeAll { evidence in
                guard case .sceneResponse(let state, let id) = evidence, state == currentState else { return true }
                guard let id else { return state != "opening_domains" }
                if id.hasPrefix("activation:") {
                    return !session.scene.acceptsActivation(String(id.dropFirst("activation:".count)))
                }
                if state == "opening_domains" { return !id.hasPrefix("domains:") }
                return !session.scene.choices.contains(where: { $0.id == id })
            }
            persistPending(actorID: actorID, sessionID: session.sessionID)
            return
        }
        guard let currentIndex = State.order.firstIndex(of: currentState) else {
            return
        }
        pendingEvidence.removeAll { evidence in
            guard let expected = expectedState(for: evidence),
                  let expectedIndex = State.order.firstIndex(of: expected) else {
                return false
            }
            return expectedIndex < currentIndex
        }
        if let actorID, let session {
            persistPending(actorID: actorID, sessionID: session.sessionID)
        }
    }

    private func evidenceMatches(
        _ evidence: OnboardingGuideEvidence,
        state: String
    ) -> Bool {
        if case .noteCreated = evidence {
            return state == State.elicitSignal
        }
        return expectedState(for: evidence) == state
    }

    private func expectedState(
        for evidence: OnboardingGuideEvidence
    ) -> String? {
        switch evidence {
        case .skipSession:
            return nil
        case .sceneResponse(let state, _):
            return state
        case .noteCreated:
            return State.elicitSignal
        case .deepenChoice:
            return State.deepenSignal
        case .flowViewed:
            return State.curatorIntro
        case .flowCardSaved, .flowCardDismissed:
            return State.exploreCard
        case .sparkStarted:
            return State.sparkIntro
        case .sparkResultsViewed:
            return State.sparkResults
        case .sparkResultSaved:
            return State.saveMaterial
        case .mergeStarted:
            return State.mergeIntro
        case .mergeCommitted:
            return State.mergePreview
        case .libraryViewed:
            return State.libraryIntro
        }
    }

    private func responseInput(
        for evidence: OnboardingGuideEvidence
    ) -> OnboardingGuideInput? {
        switch evidence {
        case .sceneResponse(_, let id):
            return id.map(OnboardingGuideInput.choice) ?? .skip
        case .skipSession:
            return nil
        case .noteCreated(_, let content):
            return .text(content)
        case .deepenChoice(let id):
            return .choice(id)
        case .flowViewed:
            return .choice("activation:flow.viewed")
        case .flowCardSaved:
            return .choice("activation:explore.card_saved")
        case .flowCardDismissed:
            return .choice("activation:explore.card_dismissed")
        case .sparkStarted:
            return .choice("activation:spark.started")
        case .sparkResultsViewed:
            return .choice("activation:spark.results_viewed")
        case .sparkResultSaved:
            return .choice("activation:spark.result_saved")
        case .mergeStarted:
            return .choice("activation:merge.started")
        case .mergeCommitted:
            return .choice("activation:merge.committed")
        case .libraryViewed:
            return .choice("activation:library.viewed")
        }
    }

    private func persistPending(actorID: String, sessionID: String) {
        persistence.savePendingEvidence(
            pendingEvidence,
            actorID: actorID,
            sessionID: sessionID
        )
    }

    private func clearPersistence(for session: OnboardingGuideSession) {
        pendingEvidence = []
        if let actorID {
            persistence.clear(actorID: actorID, sessionID: session.sessionID)
        }
    }

    private func recoverStale(_ old: OnboardingGuideSession, actorID: String) {
        isSending = false
        guard mayRefreshConflict else {
            if phase != .skipped { failLoad(.stale) }
            return
        }
        clearPersistence(for: old)
        load(actorID: actorID, mayRefreshConflict: false)
    }

    private func failLoad(_ error: OnboardingGuideError) {
        if error == .stale, mayRefreshConflict, let actorID {
            load(actorID: actorID, mayRefreshConflict: false)
            return
        }
        lastError = error
        phase = .unavailable
    }
}
