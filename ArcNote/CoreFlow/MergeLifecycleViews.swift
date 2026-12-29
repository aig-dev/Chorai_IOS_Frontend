import Combine
import CoreFlow
import SwiftUI

enum MergeSessionStorageConfiguration {
    static var keyPrefix: String {
        ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE"
        ].map { "chorai.merge.session.\($0)" }
            ?? "chorai.merge.session"
    }
}

enum MergeTaskStorageConfiguration {
    static var keyPrefix: String {
        ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE"
        ].map { "chorai.merge.tasks.\($0)" }
            ?? "chorai.merge.tasks"
    }
}

struct MergeView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var authManager = AuthManager.shared
    @StateObject private var candidates: MergeCandidateStore
    private let onboardingStore: OnboardingGuideStore?
    private let contextualTipStore: ContextualGuideTipStore?

    init(
        cardId: String,
        onboardingStore: OnboardingGuideStore? = nil,
        contextualTipStore: ContextualGuideTipStore? = nil
    ) {
        self.onboardingStore = onboardingStore
        self.contextualTipStore = contextualTipStore
        _candidates = StateObject(
            wrappedValue: MergeCandidateStore(anchorCardID: cardId)
        )
    }

    var body: some View {
        Group {
            if authManager.currentUser?.id != nil,
               let anchor = candidates.anchorCard {
                NewMergeSessionHost(
                    anchor: anchor,
                    candidates: candidates,
                    onBack: dismiss.callAsFunction,
                    onboardingStore: onboardingStore,
                    contextualTipStore: contextualTipStore
                )
            } else if let error = candidates.anchorError {
                MergeEntryFailureView(
                    message: error,
                    onBack: dismiss.callAsFunction,
                    onRetry: candidates.retryAnchor
                )
            } else {
                MergeEntryLoadingView(onBack: dismiss.callAsFunction)
            }
        }
        .task {
            candidates.load()
        }
    }
}

private struct NewMergeSessionHost: View {
    @EnvironmentObject private var mergeCoordinator: MergeTaskCoordinator
    @State private var draft: MergeDraftSession?

    let anchor: MergeCard
    @ObservedObject var candidates: MergeCandidateStore
    let onBack: () -> Void
    let onboardingStore: OnboardingGuideStore?
    let contextualTipStore: ContextualGuideTipStore?

    var body: some View {
        Group {
            if let draft {
                NewMergeSessionDraftHost(
                    draft: draft,
                    candidates: candidates,
                    onBack: abandonDraftAndDismiss,
                    onboardingStore: onboardingStore,
                    contextualTipStore: contextualTipStore
                )
            } else {
                MergeEntryLoadingView(onBack: abandonDraftAndDismiss)
                    .task(id: mergeCoordinator.canStartDraft) {
                        guard draft == nil, mergeCoordinator.canStartDraft else { return }
                        draft = mergeCoordinator.makeDraft(
                            anchor: anchor.coreMergeSource
                        )
                }
            }
        }
        .onDisappear {
            abandonDraftIfNeeded()
        }
    }

    private func abandonDraftAndDismiss() {
        abandonDraftIfNeeded()
        onBack()
    }

    private func abandonDraftIfNeeded() {
        guard let draft else { return }
        mergeCoordinator.abandon(draft)
    }
}

private struct NewMergeSessionDraftHost: View {
    @EnvironmentObject private var mergeCoordinator: MergeTaskCoordinator
    @StateObject private var store: MergeSessionStore
    @State private var adoptionRetryJobID: String?

    let draft: MergeDraftSession
    @ObservedObject var candidates: MergeCandidateStore
    let onBack: () -> Void
    let onboardingStore: OnboardingGuideStore?
    let contextualTipStore: ContextualGuideTipStore?

    init(
        draft: MergeDraftSession,
        candidates: MergeCandidateStore,
        onBack: @escaping () -> Void,
        onboardingStore: OnboardingGuideStore?,
        contextualTipStore: ContextualGuideTipStore?
    ) {
        self.draft = draft
        self.candidates = candidates
        self.onBack = onBack
        self.onboardingStore = onboardingStore
        self.contextualTipStore = contextualTipStore
        _store = StateObject(wrappedValue: draft.store)
    }

    var body: some View {
        MergeLifecycleView(
            store: store,
            candidates: candidates,
            onBack: onBack,
            onJobAccepted: adopt,
            failureCancellationIntent: .working,
            canCancelFailure: store.canCancelCanonicalJob,
            onRetryFailure: nil,
            onCancelFailure: store.cancel,
            onRemoveFailure: nil,
            onboardingStore: onboardingStore,
            contextualTipStore: contextualTipStore
        )
        .task {
            store.start()
        }
        .alert(
            "Couldn’t Keep Merge Running",
            isPresented: adoptionRetryBinding
        ) {
            Button("Retry") {
                retryAdoption()
            }
        } message: {
            Text("Keep this screen open and retry saving the merge.")
        }
    }

    private var adoptionRetryBinding: Binding<Bool> {
        Binding(
            get: { adoptionRetryJobID != nil },
            set: { isPresented in
                if !isPresented {
                    adoptionRetryJobID = nil
                }
            }
        )
    }

    private func retryAdoption() {
        guard let jobID = adoptionRetryJobID else { return }
        adoptionRetryJobID = nil
        Task { @MainActor in
            await Task.yield()
            adopt(jobID)
        }
    }

    private func adopt(_ jobID: String) {
        guard mergeCoordinator.adopt(draft) == jobID else {
            adoptionRetryJobID = jobID
            return
        }
        adoptionRetryJobID = nil
        onboardingStore?.receive(.mergeStarted(jobID: jobID))
        Task { @MainActor in
            await Task.yield()
            onBack()
        }
    }
}

struct ExistingMergeTaskHost: View {
    @EnvironmentObject private var mergeCoordinator: MergeTaskCoordinator
    let jobID: String

    var body: some View {
        if let store = mergeCoordinator.session(jobID: jobID) {
            let failureActions = mergeCoordinator.failureActions(jobID: jobID)
            ExistingMergeTaskSessionHost(
                store: store,
                canRetryFailure: failureActions.contains(.retry),
                canCancelFailure: failureActions.contains(.cancel),
                canRemoveFailure: failureActions.contains(.remove),
                onBack: mergeCoordinator.minimize,
                onRetryFailure: {
                    mergeCoordinator.retryFailed(jobID: jobID)
                },
                onCancelFailure: {
                    mergeCoordinator.cancelFailed(jobID: jobID)
                },
                onRemoveFailure: {
                    mergeCoordinator.removeFailed(jobID: jobID)
                }
            )
            .id(jobID)
        } else {
            MergeEntryFailureView(
                message: "Merge unavailable",
                onBack: mergeCoordinator.minimize,
                onRetry: { mergeCoordinator.present(jobID: jobID) }
            )
        }
    }
}

private struct ExistingMergeTaskSessionHost: View {
    @ObservedObject var store: MergeSessionStore
    @StateObject private var candidates: MergeCandidateStore
    let canRetryFailure: Bool
    let canCancelFailure: Bool
    let canRemoveFailure: Bool
    let onBack: () -> Void
    let onRetryFailure: () -> Void
    let onCancelFailure: () -> Void
    let onRemoveFailure: () -> Void

    init(
        store: MergeSessionStore,
        canRetryFailure: Bool,
        canCancelFailure: Bool,
        canRemoveFailure: Bool,
        onBack: @escaping () -> Void,
        onRetryFailure: @escaping () -> Void,
        onCancelFailure: @escaping () -> Void,
        onRemoveFailure: @escaping () -> Void
    ) {
        self.store = store
        self.canRetryFailure = canRetryFailure
        self.canCancelFailure = canCancelFailure
        self.canRemoveFailure = canRemoveFailure
        self.onBack = onBack
        self.onRetryFailure = onRetryFailure
        self.onCancelFailure = onCancelFailure
        self.onRemoveFailure = onRemoveFailure
        _candidates = StateObject(
            wrappedValue: MergeCandidateStore(
                anchorCardID: store.anchor.assetID
            )
        )
    }

    var body: some View {
        MergeLifecycleView(
            store: store,
            candidates: candidates,
            onBack: onBack,
            onJobAccepted: nil,
            failureCancellationIntent: .failure,
            canRetryFailure: canRetryFailure,
            canCancelFailure: canCancelFailure,
            canRemoveFailure: canRemoveFailure,
            onRetryFailure: onRetryFailure,
            onCancelFailure: onCancelFailure,
            onRemoveFailure: onRemoveFailure,
            onboardingStore: nil,
            contextualTipStore: nil
        )
        .task {
            candidates.load()
        }
    }
}

@MainActor
final class MergeCandidateStore: ObservableObject {
    @Published private(set) var anchorCard: MergeCard?
    @Published private(set) var cards: [MergeCard] = []
    @Published private(set) var isLoadingCards = false
    @Published private(set) var cardsError: String?
    @Published private(set) var anchorError: String?

    private let anchorCardID: String
    private let network: NetworkManager?
    #if DEBUG
    private var fixtureCards: [MergeCard]?
    #endif
    private var anchorCancellable: AnyCancellable?
    private var cardsCancellable: AnyCancellable?
    private var searchTask: Task<Void, Never>?
    private var hasLoaded = false

    init(
        anchorCardID: String,
        network: NetworkManager = .shared
    ) {
        self.anchorCardID = anchorCardID
        self.network = network
    }

    #if DEBUG
    init(fixtureAnchor: MergeCard, cards: [MergeCard]) {
        anchorCardID = fixtureAnchor.id
        network = nil
        anchorCard = fixtureAnchor
        self.cards = cards
        fixtureCards = cards
        hasLoaded = true
    }
    #endif

    func load() {
        guard !hasLoaded else { return }
        hasLoaded = true
        loadAnchor()
        loadCards(search: "")
    }

    func retryAnchor() {
        anchorError = nil
        loadAnchor()
    }

    func scheduleSearch(_ rawQuery: String) {
        searchTask?.cancel()
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask = Task { [weak self] in
            if !query.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard !Task.isCancelled else { return }
            self?.loadCards(search: query)
        }
    }

    private func loadAnchor() {
        guard let network else { return }
        anchorCancellable = network.getCard(id: anchorCardID)
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { [weak self] completion in
                    guard case .failure = completion else { return }
                    self?.anchorError = "Card unavailable"
                },
                receiveValue: { [weak self] response in
                    guard response.success else {
                        self?.anchorError = "Card unavailable"
                        return
                    }
                    guard response.data.id == self?.anchorCardID,
                          let version = response.data.noteDocumentVersionID,
                          !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        self?.anchorError = "This note hasn’t synced yet. Try again after syncing."
                        return
                    }
                    self?.anchorError = nil
                    self?.anchorCard = MergeCard(
                        id: response.data.id,
                        versionID: version,
                        date: Self.relativeDate(response.data.createdAt),
                        content: response.data.content,
                        contentJSON: response.data.contentJSON,
                        backgroundMediaRef: response.data.backgroundMediaRef,
                        tags: response.data.tags,
                        isUserCard: !response.data.isOwner && response.data.author != nil,
                        userName: response.data.author?.username,
                        avatarUrl: response.data.author?.avatar,
                        favoriteCount: response.data.favoriteCount,
                        rate: response.data.rate
                    )
                }
            )
    }

    private func loadCards(search: String) {
        #if DEBUG
        if let fixtureCards {
            cards = search.isEmpty ? fixtureCards : fixtureCards.filter {
                ($0.content + " " + $0.tags.joined(separator: " "))
                    .localizedCaseInsensitiveContains(search)
            }
            return
        }
        #endif
        guard let network else { return }
        isLoadingCards = true
        cardsError = nil
        cardsCancellable?.cancel()
        cardsCancellable = network.getUserAllCards(
            searchType: "own+favorited",
            search: search,
            limit: 50,
            cardId: anchorCardID
        )
        .receive(on: DispatchQueue.main)
        .sink(
            receiveCompletion: { [weak self] completion in
                self?.isLoadingCards = false
                if case .failure = completion {
                    self?.cardsError = "Cards unavailable"
                }
            },
            receiveValue: { [weak self] response in
                guard let self else { return }
                cardsError = nil
                cards = Self.mergeCards(
                    response.data.ownCards
                        + response.data.favoritedCards,
                    excluding: anchorCardID
                )
            }
        )
    }

    private static func mergeCards(
        _ values: [UserAllCard],
        excluding anchorCardID: String
    ) -> [MergeCard] {
        var seen = Set([anchorCardID])
        return values.compactMap { card in
            guard seen.insert(card.id).inserted else { return nil }
            return MergeCard(
                id: card.id,
                versionID: card.noteDocumentVersionID,
                date: relativeDate(card.createdAt),
                content: card.content,
                contentJSON: card.contentJSON,
                backgroundMediaRef: card.backgroundMediaRef,
                tags: card.tags,
                isUserCard: card.isOwner != true && card.ownerActorId != AuthManager.shared.currentUser?.id && card.author != nil,
                userName: card.author?.username,
                avatarUrl: card.author?.avatar,
                favoriteCount: card.favoriteCount,
                rate: card.rate
            )
        }
    }

    private static func relativeDate(_ raw: String) -> String {
        let parser = ISO8601DateFormatter()
        guard let date = parser.date(from: raw) else { return "" }
        let days = Calendar.current.dateComponents(
            [.day],
            from: date,
            to: Date()
        ).day ?? 0
        switch days {
        case ...0: return "Today"
        case 1: return "Yesterday"
        default: return "\(days) days ago"
        }
    }
}

private enum MergeCancellationIntent {
    case working
    case failure
}

private struct MergeLifecycleView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject var store: MergeSessionStore
    @ObservedObject var candidates: MergeCandidateStore
    @StateObject private var consent = AIConsentFlow()
    @State private var searchText = ""
    @State private var sourceImages: [String: String] = [:]
    @FocusState private var isTextInputFocused: Bool
    @State private var pendingCancellationIntent: MergeCancellationIntent?

    private let onBack: () -> Void
    private let onJobAccepted: ((String) -> Void)?
    private let failureCancellationIntent: MergeCancellationIntent
    private let canRetryFailure: Bool
    private let canCancelFailure: Bool
    private let canRemoveFailure: Bool
    private let onRetryFailure: (() -> Void)?
    private let onCancelFailure: () -> Void
    private let onRemoveFailure: (() -> Void)?
    private let onboardingStore: OnboardingGuideStore?
    private let contextualTipStore: ContextualGuideTipStore?

    init(
        store: MergeSessionStore,
        candidates: MergeCandidateStore,
        onBack: @escaping () -> Void,
        onJobAccepted: ((String) -> Void)?,
        failureCancellationIntent: MergeCancellationIntent,
        canRetryFailure: Bool = true,
        canCancelFailure: Bool = false,
        canRemoveFailure: Bool = false,
        onRetryFailure: (() -> Void)?,
        onCancelFailure: @escaping () -> Void,
        onRemoveFailure: (() -> Void)?,
        onboardingStore: OnboardingGuideStore?,
        contextualTipStore: ContextualGuideTipStore?
    ) {
        self.store = store
        self.candidates = candidates
        self.onBack = onBack
        self.onJobAccepted = onJobAccepted
        self.failureCancellationIntent = failureCancellationIntent
        self.canRetryFailure = canRetryFailure
        self.canCancelFailure = canCancelFailure
        self.canRemoveFailure = canRemoveFailure
        self.onRetryFailure = onRetryFailure
        self.onCancelFailure = onCancelFailure
        self.onRemoveFailure = onRemoveFailure
        self.onboardingStore = onboardingStore
        self.contextualTipStore = contextualTipStore
    }

    private var isMergeTipVisible: Bool {
        contextualTipStore?.isVisible(
            .mergeAction,
            onboardingState: onboardingStore?.contextualTipState,
            targetIsVisible: store.canCreate
        ) ?? false
    }

    private func dismissMergeTipIfVisible() {
        guard isMergeTipVisible else { return }
        contextualTipStore?.dismiss(
            .mergeAction,
            onboardingState: onboardingStore?.contextualTipState,
            targetIsVisible: store.canCreate
        )
    }

    var body: some View {
        KeyboardStableViewport(isFocused: isTextInputFocused) { _ in
            VStack(spacing: 0) {
                if !isArtifactPresentation {
                    header
                }
                if !isArtifactPresentation,
                   let onboardingStore {
                    OnboardingGuideLine(
                        store: onboardingStore,
                        allowedStates: [
                            "product_merge_intro",
                            "product_merge_preview"
                        ]
                    )
                    .adaptiveContentGutter()
                    .padding(.bottom, 10)
                }
                phaseContent
            }
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .top
            )
            .background { atmosphere }
        }
        .aiProcessingSheet(consent)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if case .selection = store.phase {
                VStack(spacing: 0) {
                    if !sourceImages.isEmpty, !isTextInputFocused {
                        MergeSourceOrder(sources: store.selectedSources, images: sourceImages) { id in
                            store.setSubject(assetID: id)
                        }
                        .padding(.top, 6)
                        .padding(.horizontal, 22)
                        .background(ChoraiTheme.background)
                    }
                    selectionAction
                }
            }
        }
        .foregroundStyle(ChoraiTheme.ink)
        .overlay(alignment: .topLeading) {
            automationAnchors
        }
        .navigationBarHidden(true)
        .navigationBarBackButtonHidden(true)

        .confirmationDialog(
            "Cancel Merge?",
            isPresented: cancelConfirmation,
            titleVisibility: .visible
        ) {
            Button("Cancel Merge", role: .destructive) {
                let intent = pendingCancellationIntent
                pendingCancellationIntent = nil
                switch intent {
                case .working:
                    store.cancel()
                case .failure:
                    onCancelFailure()
                case nil:
                    break
                }
            }
            Button("Keep Merging", role: .cancel) {}
        }
        .onAppear {
            if !isArtifactPresentation, case .selection = store.phase {
                onboardingStore?.activate("merge.opened")
            }
        }
        .onChange(of: searchText) { query in
            dismissMergeTipIfVisible()
            candidates.scheduleSearch(query)
        }
        .onChange(of: isTextInputFocused) { isFocused in
            if isFocused {
                dismissMergeTipIfVisible()
            }
        }
        .onChange(of: store.job?.jobID) { jobID in
            guard let jobID, !jobID.isEmpty else { return }
            onJobAccepted?(jobID)
        }
        .gesture(
            DragGesture()
                .onEnded { value in
                    guard !isArtifactPresentation,
                          value.startLocation.x <= 32,
                          value.translation.width > 100,
                          abs(value.translation.height) < 50 else {
                        return
                    }
                    dismissMergeTipIfVisible()
                    onBack()
                }
        )
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.22),
            value: phaseIdentity
        )
    }

    private var cancelConfirmation: Binding<Bool> {
        Binding(
            get: { pendingCancellationIntent != nil },
            set: { isPresented in
                if !isPresented {
                    pendingCancellationIntent = nil
                }
            }
        )
    }

    private var atmosphere: some View {
        ChoraiBackground()
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                dismissMergeTipIfVisible()
                onBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("merge.back")
            .choraiGlassSurface(cornerRadius: 22)

            Spacer()

            Text("Merge")
                .font(.headline)
                .foregroundStyle(.primary)

            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .adaptiveContentGutter()
        .padding(.top, 4)
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch store.phase {
        case .selection:
            selectionContent
        case .idle, .checkingAvailability:
            quietState(label: "Checking", identifier: "merge.phase.checking")
        case .creating:
            quietState(label: "Weaving", identifier: "merge.phase.creating")
        case .weaving where store.isAwaitingOriginalResult:
            quietState(label: "Confirming result", identifier: "merge.phase.result-unconfirmed")
        case .weaving:
            quietState(label: "Weaving", identifier: "merge.phase.weaving")
        case .loadingArtifact:
            quietState(label: "Opening", identifier: "merge.phase.artifact-loading")
        case .ready:
            artifactContent
        case .committing:
            artifactContent
        case .cancelling:
            if store.artifact != nil {
                artifactContent
            } else {
                quietState(label: "Cancelling", identifier: "merge.phase.cancelling")
            }
        case .paused(.validation(code: "MERGE_IMAGE_INPUTS_UNAVAILABLE")):
            imageInputsUnavailableContent
        case .paused where store.isAwaitingOriginalResult:
            recoverableContent(label: "Confirming result", identifier: "merge.phase.result-unconfirmed")
        case .paused:
            recoverableContent(label: "Paused", identifier: "merge.phase.paused")
        case .failed where store.needsImageAnalysis:
            recoverableContent(label: "Waiting for image analysis", identifier: "merge.phase.pending-media")
        case .failed where store.isProcessingDenied:
            recoverableContent(label: "Merge stopped", identifier: "merge.phase.processing-denied")
        case .failed:
            recoverableContent(label: "Couldn’t weave", identifier: "merge.phase.failed")
        case .cancelled:
            terminalContent(label: "Cancelled", identifier: "merge.phase.cancelled")
        case .completed(let assetID):
            if assetID == nil, onRemoveFailure != nil {
                recoverableContent(
                    label: "Couldn’t open card",
                    identifier: "merge.phase.failed"
                )
            } else {
                terminalContent(label: "Saved", identifier: "merge.phase.completed")
                    .overlay(alignment: .topLeading) {
                        if let assetID {
                            automationText(
                                assetID,
                                identifier: "merge.completed.asset-id"
                            )
                        }
                    }
            }
        }
    }

    private var selectionContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Bring a few\nideas together.")
                        .font(.system(.largeTitle, design: .serif).weight(.medium))
                    Text("Choose notes from your Library and collections. Your originals remain intact.")
                        .font(.subheadline)
                        .foregroundStyle(ChoraiTheme.secondaryInk)
                }
                .padding(.horizontal, 22)
                .padding(.top, 16)

                Text("STARTING NOTE")
                    .font(.caption2.weight(.semibold)).tracking(1.4)
                    .foregroundStyle(ChoraiTheme.secondaryInk)
                    .padding(.horizontal, 22)
                if let anchor = candidates.anchorCard {
                    FixedMergeCardView(card: anchor)
                        .accessibilityIdentifier("merge.anchor.card")
                }

                searchBar

                Text("ADD SOURCES")
                    .font(.caption2.weight(.semibold)).tracking(1.4)
                    .foregroundStyle(ChoraiTheme.secondaryInk)
                    .padding(.horizontal, 22)
                LazyVStack(spacing: 10) {
                    if candidates.isLoadingCards && candidates.cards.isEmpty {
                        ProgressView().tint(ChoraiTheme.accent).padding(.vertical, 32)
                    } else if let error = candidates.cardsError {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(ChoraiTheme.secondaryInk)
                            .padding(.vertical, 32)
                            .accessibilityIdentifier("merge.cards.error")
                    } else if candidates.cards.isEmpty {
                        Text("No cards")
                            .font(.subheadline)
                            .foregroundStyle(ChoraiTheme.secondaryInk)
                            .padding(.vertical, 32)
                            .accessibilityIdentifier("merge.cards.empty-message")
                    } else {
                        ForEach(candidates.cards) { card in
                            MergeCardView(
                                card: card,
                                isSelected: store.selectedSources.contains { $0.assetID == card.id },
                                onToggleSelection: {
                                    dismissMergeTipIfVisible()
                                    let previousCount = store.selectedSources.count
                                    store.toggleSelection(card.coreMergeSource)
                                    if store.selectedSources.count > previousCount {
                                        onboardingStore?.activate("merge.card_selected")
                                    }
                                }
                            )
                            .accessibilityHint(
                                store.selectedSources.contains { $0.assetID == card.id }
                                    ? "Remove from Merge" : "Select for Merge"
                            )
                        }
                    }
                }
            }
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxHeight: .infinity, alignment: .top)
        .task(id: store.selectedSources) {
            let selection = store.selectedSources
            let cards = [candidates.anchorCard].compactMap { $0 } + candidates.cards
            let selected = cards.compactMap { card -> (String, String)? in
                guard selection.contains(where: { $0.assetID == card.id && $0.versionID == card.versionID }),
                      let json = card.contentJSON else { return nil }
                return (card.id, json)
            }
            let refs = await Task.detached(priority: .userInitiated) {
                var images: [String: String] = [:]
                for (id, document) in selected {
                    let preview = LibraryCardPreviewParser.parse(content: "", contentJSON: document,
                                                                  allowsLocalImages: true)
                    if let ref = preview.imageMediaRef, NoteReaderMediaURL.canonical(ref) { images[id] = ref }
                }
                return images
            }.value
            guard !Task.isCancelled, selection == store.selectedSources else { return }
            // Searches can hide earlier choices. Keep their original previews.
            let ids = Set(selection.map(\.assetID))
            sourceImages = sourceImages.filter { ids.contains($0.key) }.merging(refs) { _, new in new }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(ChoraiTheme.secondaryInk)

            TextField("Search notes and collections", text: $searchText)
                .textFieldStyle(.plain)
                .foregroundStyle(ChoraiTheme.ink)
                .focused($isTextInputFocused)
                .accessibilityIdentifier("merge.search.input")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .choraiGlassSurface(cornerRadius: 18)
        .padding(.horizontal, 22)
    }

    private func retryMerge() {
        if let onRetryFailure { onRetryFailure() } else { store.retry() }
    }

    private func reviewCreation(_ action: @escaping @MainActor () -> Void) {
        guard store.requiresAIProcessingChoice else { action(); return }
        let selection = store.selectedSources
        Task {
            await consent.request { allowed in
                guard allowed, selection == store.selectedSources else { return }
                action()
            }
        }
    }

    private var selectionAction: some View {
        MergeSelectionPrimaryAction(
            count: store.selectedSources.count,
            isEnabled: store.canCreate
        ) {
            contextualTipStore?.complete(
                .mergeAction,
                onboardingState: onboardingStore?.contextualTipState,
                targetIsVisible: store.canCreate
            )
            reviewCreation { store.create() }
        }
        .overlay {
            ContextualGuideTargetHalo(
                isVisible: isMergeTipVisible
            )
        }
        .overlay(alignment: .topTrailing) {
            if let contextualTipStore {
                ContextualGuideCallout(
                    store: contextualTipStore,
                    tip: .mergeAction,
                    onboardingState: onboardingStore?.contextualTipState,
                    targetIsVisible: store.canCreate
                )
                .offset(y: -58)
            }
        }
    }

    private var artifactContent: some View {
        Group {
            if store.artifact != nil {
                MergeArtifactEditorHost(store: store, onBack: onBack)
                    .overlay(alignment: .topLeading) {
                        automationText("ready", identifier: "merge.artifact.ready")
                    }
            }
        }
        .background { ChoraiBackground() }
    }

    private var mergeStatusDetail: String? {
        if store.needsImageAnalysis {
            if let position = store.pendingImage {
                return "An image in source \(position.source) still needs analysis. It’s item \(position.unit), counting text and images across all sources. Try again later."
            }
            return "An image still needs analysis. Try again later with the same notes."
        }
        if store.isAwaitingOriginalResult, store.activeSnapshot?.lastErrorCode == "IMAGE_RESULT_UNCONFIRMED" {
            return "We’re checking the original image. You can leave and reopen this task without generating another image."
        }
        if store.isAwaitingOriginalResult {
            return "We’re checking the original result. Keep this task; checking again won’t start another Merge."
        }
        if store.isProcessingDenied {
            return "AI permission changed for you or a source author. This Merge has stopped. Review permissions before starting a new Merge."
        }
        return nil
    }

    private func quietState(
        label: String,
        identifier: String
    ) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Image("loading_logo")
                .resizable()
                .scaledToFit()
                .frame(width: 54, height: 54)
            Text(label)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(ChoraiTheme.secondaryInk)
            if let detail = mergeStatusDetail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(ChoraiTheme.secondaryInk)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("merge.status.explanation")
            }
            Spacer()

            if store.canCancelCanonicalJob {
                MergeLifecycleAction(
                    systemImage: nil,
                    assetImage: nil,
                    title: "Cancel",
                    isFilled: false,
                    accessibilityLabel: "Cancel",
                    accessibilityIdentifier: "merge.cancel"
                ) {
                    pendingCancellationIntent = .working
                }
                .adaptiveContentGutter()
                .padding(.bottom, 18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            automationText(label, identifier: identifier)
        }
    }

    private var imageInputsUnavailableContent: some View {
        VStack(spacing: 20) {
            Spacer()
            Text("Choose text-only notes")
                .font(.headline)
                .accessibilityIdentifier("merge.phase.image-inputs-unavailable")
            Text("Image Merge is not available yet. Go back to change your starting note, or choose different sources.")
                .font(.subheadline)
                .foregroundStyle(ChoraiTheme.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
            MergeLifecycleAction(
                systemImage: nil,
                assetImage: nil,
                title: store.activeSnapshot == nil ? "Choose notes" : "Back",
                isFilled: true,
                accessibilityLabel: store.activeSnapshot == nil ? "Choose notes" : "Back",
                accessibilityIdentifier: store.activeSnapshot == nil ? "merge.choose-notes" : "merge.image-inputs.back"
            ) {
                if store.activeSnapshot == nil {
                    store.retry()
                } else {
                    onBack()
                }
            }
            .disabled(store.isOperationInFlight)
            .adaptiveContentGutter()
            .padding(.bottom, 20)
        }
    }

    private func recoverableContent(
        label: String,
        identifier: String
    ) -> some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "arrow.triangle.merge")
                .resizable()
                .scaledToFit()
                .frame(width: 52, height: 52)
            Text(label)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ChoraiTheme.secondaryInk)
            if let detail = mergeStatusDetail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(ChoraiTheme.secondaryInk)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("merge.status.explanation")
            }
            Spacer()

            HStack(spacing: 16) {
                if canRemoveFailure, let onRemoveFailure {
                    MergeLifecycleAction(
                        systemImage: "xmark",
                        assetImage: nil,
                        isFilled: false,
                        accessibilityLabel: "Remove Merge",
                        accessibilityIdentifier: "merge.remove",
                        action: onRemoveFailure
                    )
                }

                if canCancelFailure {
                    MergeLifecycleAction(
                        systemImage: nil,
                        assetImage: nil,
                        title: "Cancel",
                        isFilled: false,
                        accessibilityLabel: "Cancel",
                        accessibilityIdentifier: "merge.cancel"
                    ) {
                        pendingCancellationIntent = failureCancellationIntent
                    }
                }

                if canRetryFailure && !store.isProcessingDenied {
                    MergeLifecycleAction(
                        systemImage: nil,
                        assetImage: store.isAwaitingOriginalResult ? nil : "menu_merge",
                        title: store.isAwaitingOriginalResult ? "Check again" : nil,
                        isFilled: true,
                        accessibilityLabel: store.isAwaitingOriginalResult ? "Check original Merge" : "Retry Merge",
                        accessibilityIdentifier: "merge.retry"
                    ) {
                        if !store.isAwaitingOriginalResult, let current = store.activeSnapshot,
                           current.jobID == nil || current.lastStatus == .failed || store.notFoundResource == .jobStatus {
                            reviewCreation { retryMerge() }
                        } else {
                            retryMerge()
                        }
                    }
                }
            }
            .adaptiveContentGutter()
            .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            automationText(label, identifier: identifier)
        }
    }

    private func terminalContent(
        label: String,
        identifier: String
    ) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "arrow.triangle.merge")
                .resizable()
                .scaledToFit()
                .frame(width: 54, height: 54)
            Text(label)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ChoraiTheme.secondaryInk)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            automationText(label, identifier: identifier)
        }
    }

    private var automationAnchors: some View {
        VStack(spacing: 1) {
            automationText("loaded", identifier: "screen.merge.loaded")
            automationText(
                store.anchor.assetID,
                identifier: "merge.source.card-id"
            )

            if candidates.isLoadingCards {
                automationText("loading", identifier: "merge.cards.loading")
            } else if candidates.cards.isEmpty {
                automationText("empty", identifier: "merge.cards.empty")
            } else {
                automationText("loaded", identifier: "merge.cards.loaded")
            }

            if let job = store.job {
                automationText(job.jobID, identifier: "merge.job.id")
                automationText(
                    job.status.serverValue,
                    identifier: "merge.job.status"
                )
            }
        }
        .frame(width: 1, height: 1)
        .accessibilityElement(children: .contain)
    }

    private func automationText(
        _ value: String,
        identifier: String
    ) -> some View {
        Text(value)
            .font(.system(size: 1))
            .foregroundStyle(ChoraiTheme.ink.opacity(0.01))
            .frame(width: 1, height: 1)
            .accessibilityIdentifier(identifier)
    }

    private var phaseIdentity: String {
        switch store.phase {
        case .idle: return "idle"
        case .checkingAvailability: return "checking"
        case .selection: return "selection"
        case .creating: return "creating"
        case .weaving(let status): return status.serverValue
        case .loadingArtifact: return "artifact-loading"
        case .ready: return "ready"
        case .committing: return "committing"
        case .paused: return "paused"
        case .failed: return "failed"
        case .cancelling: return "cancelling"
        case .cancelled: return "cancelled"
        case .completed: return "completed"
        }
    }

    private var isArtifactPresentation: Bool {
        guard store.artifact != nil else { return false }
        switch store.phase {
        case .ready, .committing, .cancelling:
            return true
        default:
            return false
        }
    }

}

struct MergeSourceOrder: View {
    let sources: [MergeSource]
    let images: [String: String]
    var choose: ((String) -> Void)?

    private var subject: String? { sources.first { images[$0.id] != nil }?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(choose == nil ? "Source order" : "The first image sets the subject.")
                .font(.caption)
                .foregroundStyle(ChoraiTheme.secondaryInk)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 7) {
                    ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                        let primary = source.id == subject
                        let action = primary ? "Subject" : (choose != nil && images[source.id] != nil ? "Set as subject" : "Source")
                        Button { choose?(source.id) } label: {
                            VStack(spacing: 4) {
                                thumbnail(source)
                                    .frame(width: 80, height: 46)
                                    .background(ChoraiTheme.raisedSurface)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay {
                                        if primary {
                                            RoundedRectangle(cornerRadius: 10).strokeBorder(ChoraiTheme.accent, lineWidth: 2)
                                        }
                                    }
                                    .overlay(alignment: .topLeading) {
                                        Text("\(index + 1)")
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .frame(minWidth: 17, minHeight: 17)
                                            .background(ChoraiTheme.surface, in: Circle())
                                            .padding(2)
                                    }
                                Text(action).font(.caption.weight(.medium))
                            }
                            .foregroundStyle(primary ? ChoraiTheme.accent : ChoraiTheme.ink)
                            .frame(minWidth: 80, minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .disabled(choose == nil || primary || images[source.id] == nil)
                        .accessibilityLabel("\(index + 1) · \(action) · \(source.preview)")
                        .accessibilityIdentifier("merge.subject." + source.id)
                    }
                }
                .padding(.vertical, 2)
            }
            .id(subject)
        }
    }

    @ViewBuilder private func thumbnail(_ source: MergeSource) -> some View {
        if let ref = images[source.id], let origin = URL(string: APIConfiguration.baseURL),
           let url = NoteReaderMediaURL.target(ref: ref, assetID: source.id, origin: origin) {
            NoteMediaPreview(url: url, cardID: source.id) { phase in
                switch phase {
                case .success(let image): image.resizable().scaledToFit()
                case .failure: Image(systemName: "photo.badge.exclamationmark")
                default: ProgressView()
                }
            }
        } else {
            Text(source.preview).lineLimit(2).font(.caption)
        }
    }
}

private struct MergeSelectionPrimaryAction: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let count: Int
    let isEnabled: Bool
    let action: () -> Void

    private var label: String {
        count == 1 ? "Merge 1 card" : "Merge \(count) cards"
    }

    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(count) selected").font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("2–8 sources").font(.caption)
                    .foregroundStyle(ChoraiTheme.secondaryInk)
            }
            Spacer(minLength: 0)
            Button(action: action) {
                Label("Create Merge", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isEnabled ? ChoraiTheme.onAccent : ChoraiTheme.secondaryInk)
                    .padding(.horizontal, 22)
                    .frame(minHeight: 56)
                    .background(isEnabled ? ChoraiTheme.accent : ChoraiTheme.raisedSurface, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .accessibilityLabel(label)
            .accessibilityIdentifier("merge.action")
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(MergeSelectionActionDockSurface())
    }

}

private struct MergeSelectionActionDockSurface: View {
    @Environment(\.accessibilityReduceTransparency)
    private var reduceTransparency

    var body: some View {
        ZStack {
            if reduceTransparency {
                ChoraiTheme.background
            } else {
                Rectangle()
                    .fill(.ultraThinMaterial)
                ChoraiTheme.background
                    .opacity(0.84)
            }
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ChoraiTheme.ink.opacity(0.08))
                .frame(height: 1)
        }
        .ignoresSafeArea(edges: .bottom)
    }
}

@MainActor
private struct MergeArtifactEditorHost: View {
    @Environment(\.cardNavigationMergeCoordinator) private var mergeCoordinator
    @StateObject private var controller: MergeArtifactDraftController
    let onBack: () -> Void

    init(store: MergeSessionStore, onBack: @escaping () -> Void) {
        _controller = StateObject(
            wrappedValue: MergeArtifactDraftController(store: store)
        )
        self.onBack = onBack
    }

    var body: some View {
        MergeArtifactEditorSurface(
            controller: controller,
            onBack: onBack
        )
        .onAppear { controller.setHostVisible(true, coordinator: mergeCoordinator) }
        .onDisappear { controller.setHostVisible(false, coordinator: mergeCoordinator) }
    }
}

#if DEBUG
@MainActor
struct MergeSelectionFidelityFixtureScreen: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store: MergeSessionStore
    @StateObject private var candidates: MergeCandidateStore

    init() {
        let anchor = MergeCard(
            id: "merge-fidelity-anchor",
            versionID: "ver_merge_fidelity_anchor",
            date: "Today",
            content: "A slower morning changes the shape of a day. Leave a little room before the first thing begins.",
            tags: ["Notes", "Everyday"],
            isUserCard: false,
            rate: 1
        )
        let cards = [
            MergeCard(
                id: "merge-fidelity-candidate",
                versionID: "ver_merge_fidelity_candidate",
                date: "Yesterday",
                content: "A room feels generous when its empty spaces have a purpose. The same can be true of an interface.",
                tags: ["Design", "Space"],
                isUserCard: true,
                userName: "Mira",
                favoriteCount: 12,
                rate: 4
            ),
            MergeCard(
                id: "merge-fidelity-secondary",
                versionID: "ver_merge_fidelity_secondary",
                date: "2 days ago",
                content: "The notes we return to often begin as small observations, not finished arguments.",
                tags: ["Writing", "Attention"],
                isUserCard: false,
                rate: 6
            ),
        ]
        _candidates = StateObject(
            wrappedValue: MergeCandidateStore(fixtureAnchor: anchor, cards: cards)
        )
        _store = StateObject(wrappedValue: MergeSessionStore(
            actorID: "fixture-merge-fidelity-actor",
            anchor: anchor.coreMergeSource,
            service: MergeArtifactFixtureService(
                artifact: MergeArtifactFixtureFactory.artifact(
                    usesLongDocument: false,
                    includesLossyPassthrough: false
                ),
                behavior: .current,
                operationProbe: MergeArtifactFixtureOperationProbe()
            ),
            persistence: MergeArtifactFixturePersistence(),
            resumePersistedSession: false,
            pollDelaysNanoseconds: [0],
            pollDelayJitter: { $0 },
            maxPollAttempts: 1
        ))
    }

    var body: some View {
        MergeLifecycleView(
            store: store,
            candidates: candidates,
            onBack: dismiss.callAsFunction,
            onJobAccepted: nil,
            failureCancellationIntent: .working,
            onRetryFailure: nil,
            onCancelFailure: store.cancel,
            onRemoveFailure: nil,
            onboardingStore: nil,
            contextualTipStore: nil
        )
        .background(ChoraiTheme.background.ignoresSafeArea())
        .task { store.start() }
    }
}

@MainActor
struct MergeSelectionVisualFixtureScreen: View {
    @State private var isCandidateSelected = true
    @State private var didMerge = false

    private let customBackgroundMediaRef: String? = {
        let value = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_MERGE_BACKGROUND_URL"
        ]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }()

    private let anchorCard = MergeCard(
        id: "merge-fixture-anchor",
        versionID: "ver_merge_fixture_anchor",
        date: "Today",
        content: "A small thought worth connecting to another note.",
        tags: ["Ideas", "Writing"],
        isUserCard: false,
        rate: 1
    )
    private var candidateCard: MergeCard {
        MergeCard(
            id: "merge-fixture-candidate",
            versionID: "ver_merge_fixture_candidate",
            date: "2 days ago",
            content: "Good interfaces make related thinking feel close without making the screen feel crowded.",
            backgroundMediaRef: customBackgroundMediaRef,
            tags: ["Design", "Product"],
            isUserCard: true,
            userName: "Mira",
            favoriteCount: 12,
            rate: 4
        )
    }

    private var selectedCount: Int {
        isCandidateSelected ? 2 : 1
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                Spacer()
                Text("Merge")
                    .font(.system(size: 20, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 44, height: 44)
            }
            .foregroundStyle(ChoraiTheme.ink)
            .adaptiveContentGutter()
            .padding(.top, 4)

            FixedMergeCardView(card: anchorCard)
                .padding(.top, 12)
                .accessibilityIdentifier("merge.anchor.card")

            Rectangle()
                .fill(ChoraiTheme.ink.opacity(0.18))
                .frame(height: 1)
                .adaptiveContentGutter()
                .padding(.vertical, 16)

            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                Text("Search")
            }
            .font(.system(size: 16))
            .foregroundStyle(ChoraiTheme.secondaryInk)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(MergeSearchSurface())
            .adaptiveContentGutter()

            ScrollView {
                LazyVStack(spacing: 16) {
                    MergeCardView(
                        card: candidateCard,
                        isSelected: isCandidateSelected,
                        onToggleSelection: {
                            isCandidateSelected.toggle()
                        }
                    )

                    MergeCardView(
                        card: MergeCard(
                            id: "merge-fixture-secondary",
                            versionID: "ver_merge_fixture_secondary",
                            date: "Last week",
                            content: "A second candidate keeps the scrolling surface representative.",
                            tags: ["Research"],
                            isUserCard: false,
                            rate: 6
                        ),
                        isSelected: false,
                        onToggleSelection: {}
                    )
                }
                .padding(.top, 18)
                .padding(.bottom, 24)
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .top
        )
        .foregroundStyle(ChoraiTheme.ink)
        .background {
            ChoraiBackground()
                .clipped()
                .ignoresSafeArea()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MergeSelectionPrimaryAction(
                count: selectedCount,
                isEnabled: isCandidateSelected
            ) {
                didMerge = true
            }
            .accessibilityValue(didMerge ? "merged" : "ready")
        }
        .background(
            ChoraiTheme.background
                .ignoresSafeArea()
        )
    }

}

@MainActor
struct MergeArtifactVisualFixtureScreen: View {
    let usesLongDocument: Bool
    @StateObject private var store: MergeSessionStore
    @StateObject private var operationProbe: MergeArtifactFixtureOperationProbe
    @State private var isPresented = true

    init(usesLongDocument: Bool) {
        self.usesLongDocument = usesLongDocument
        let behavior = MergeArtifactFixtureBehavior.current
        let artifact = MergeArtifactFixtureFactory.artifact(
            usesLongDocument: usesLongDocument,
            includesLossyPassthrough: behavior.includesLossyPassthrough
        )
        let persistence = MergeArtifactFixturePersistence(
            snapshot: MergeArtifactFixtureFactory.snapshot()
        )
        let operationProbe = MergeArtifactFixtureOperationProbe()
        _operationProbe = StateObject(wrappedValue: operationProbe)
        _store = StateObject(
            wrappedValue: MergeSessionStore(
                actorID: MergeArtifactFixtureFactory.actorID,
                anchor: MergeArtifactFixtureFactory.sources[0],
                service: MergeArtifactFixtureService(
                    artifact: artifact,
                    behavior: behavior,
                    operationProbe: operationProbe
                ),
                persistence: persistence,
                pollDelaysNanoseconds: [0],
                pollDelayJitter: { $0 },
                maxPollAttempts: 1
            )
        )
    }

    var body: some View {
        ZStack {
            ChoraiTheme.background
                .ignoresSafeArea()
                .accessibilityHidden(true)

            if isPresented, store.artifact != nil {
                MergeArtifactEditorHost(
                    store: store,
                    onBack: { isPresented = false }
                )
            } else if isPresented {
                ProgressView()
                    .tint(ChoraiTheme.accent)
            } else {
                Button {
                    isPresented = true
                } label: {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 52, height: 52)
                        .background(ChoraiTheme.ink.opacity(0.16))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(ChoraiTheme.ink)
                .accessibilityLabel("Complete Merge")
                .accessibilityValue("1, complete")
                .accessibilityIdentifier("merge.task-rail")
            }
        }
        .environment(
            \.sizeCategory,
            ProcessInfo.processInfo.environment[
                "CHORAI_UI_TEST_MERGE_DYNAMIC_TYPE"
            ] == "AX5"
                ? .accessibilityExtraExtraExtraLarge
                : .large
        )
        .overlay(alignment: .topLeading) {
            VStack(spacing: 0) {
                Text(String(operationProbe.commitCallCount))
                    .accessibilityIdentifier(
                        "fixture.merge.commit-call-count"
                    )
                Text(String(operationProbe.cancelCallCount))
                    .accessibilityIdentifier(
                        "fixture.merge.cancel-call-count"
                    )
                Text(String(operationProbe.saveCallCount))
                    .accessibilityIdentifier(
                        "fixture.merge.save-call-count"
                    )
                Text(String(operationProbe.retryMatchesFirstPayload))
                    .accessibilityIdentifier(
                        "fixture.merge.retry-same-payload"
                    )
                Text(String(operationProbe.retryMatchesFirstKey))
                    .accessibilityIdentifier(
                        "fixture.merge.retry-same-key"
                    )
                Text(String(operationProbe.secondSaveUsesServerBase))
                    .accessibilityIdentifier(
                        "fixture.merge.second-save-uses-server-base"
                    )
                Text(String(
                    store.artifactDraft?.documentJSON
                        == store.artifact?.documentJSON
                ))
                .accessibilityIdentifier(
                    "fixture.merge.draft-matches-artifact-document"
                )
                Text(String(
                    store.artifactDraft?.tags
                        == store.artifact.map {
                            CardEditingTag.normalize($0.presentation.tags)
                        }
                ))
                .accessibilityIdentifier(
                    "fixture.merge.draft-matches-artifact-tags"
                )
            }
            .font(.system(size: 1))
            .foregroundStyle(ChoraiTheme.ink.opacity(0.01))
            .frame(width: 1, height: 5)
            .accessibilityElement(children: .contain)
        }
        .task {
            store.start()
        }
    }
}

private enum MergeArtifactFixtureFactory {
    static let actorID = "fixture-merge-artifact-actor"
    static let sources = [
        MergeSource(
            assetID: "fixture-source-one",
            versionID: "fixture-version-one",
            preview: "First source"
        ),
        MergeSource(
            assetID: "fixture-source-two",
            versionID: "fixture-version-two",
            preview: "Second source"
        ),
        MergeSource(
            assetID: "fixture-source-three",
            versionID: "fixture-version-three",
            preview: "Third source"
        ),
    ]

    static func snapshot() -> MergeSessionSnapshot {
        MergeSessionSnapshot(
            actorID: actorID,
            anchorAssetID: sources[0].assetID,
            anchorPreview: sources[0].preview,
            createRequest: MergeCreateRequest(
                sources: sources,
                capability: "structured_text",
                idempotencyKey: "fixture-create",
                context: [:]
            ),
            selectedCapability: "structured_text",
            jobID: "fixture-merge-wysiwyg-job",
            lastStatus: .artifactReady,
            artifactID: "fixture-merge-wysiwyg-artifact",
            commitRequest: nil,
            committedAssetID: nil
        )
    }

    static func artifact(
        usesLongDocument: Bool,
        includesLossyPassthrough: Bool
    ) -> MergeArtifact {
        let extraBlocks = usesLongDocument
            ? #",{"content":[{"text":"An additional long-fixture paragraph keeps compact phones honest.","type":"text"}],"id":"blk_fixture_extra","type":"paragraph"}"#
            : ""
        let passthroughBlock = includesLossyPassthrough
            ? #",{"content":[{"text":"Preserved passthrough quote","type":"text"}],"id":"blk_fixture_quote","type":"quote"}"#
            : ""
        let baseDocument =
            #"{"blocks":[{"content":[{"styles":{"bold":true},"text":"A durable merged insight","type":"text"}],"id":"blk_fixture_heading","props":{"level":2},"type":"heading"},{"content":[{"text":"Clarity comes from keeping related ideas visible on one editable surface.","type":"text"}],"id":"blk_fixture_intro","type":"paragraph"},{"content":[{"text":"Scrolling is preview, and a tap edits the exact same document.","type":"text"}],"id":"blk_fixture_scroll","type":"paragraph"},{"content":[{"styles":{"italic":true},"text":"The card keeps its typography, frame, and material while focus changes.","type":"text"}],"id":"blk_fixture_focus","type":"paragraph"},{"content":[{"text":"Tags stay aligned with the Card Editor and never gain colored dots.","type":"text"}],"id":"blk_fixture_tags","type":"bullet_list"},{"content":[{"text":"Local snapshots survive minimizing the completed task.","type":"text"}],"id":"blk_fixture_restore","type":"paragraph"},{"content":[{"text":"Final WYSIWYG fixture paragraph.","type":"text"}],"id":"blk_fixture_final","type":"paragraph"}"#
        let documentSuffix =
            #"],"meta":{"producer":"merge.fixture","route":"text_fusion"},"schemaVersion":"card_doc.v1"}"#
        let documentJSON = Data(
            (baseDocument + passthroughBlock + extraBlocks + documentSuffix).utf8
        )
        var legacyBlocks = [
            "A durable merged insight",
            "Clarity comes from keeping related ideas visible on one editable surface.",
            "Scrolling is preview, and a tap edits the exact same document.",
            "The card keeps its typography, frame, and material while focus changes.",
            "Tags stay aligned with the Card Editor and never gain colored dots.",
            "Local snapshots survive minimizing the completed task.",
            "Final WYSIWYG fixture paragraph.",
        ].enumerated().map { index, text in
            MergeBlock(
                id: "blk_fixture_legacy_\(index)",
                type: index == 0 ? "heading" : "paragraph",
                content: [
                    MergeInline(type: "text", text: text, properties: [:])
                ],
                properties: [:],
                children: []
            )
        }
        if includesLossyPassthrough {
            legacyBlocks.append(
                MergeBlock(
                    id: "blk_fixture_quote",
                    type: "quote",
                    content: [
                        MergeInline(
                            type: "text",
                            text: "Preserved passthrough quote",
                            properties: [:]
                        )
                    ],
                    properties: [:],
                    children: []
                )
            )
        }
        return MergeArtifact(
            artifactID: "fixture-merge-wysiwyg-artifact",
            jobID: "fixture-merge-wysiwyg-job",
            capabilityID: "structured_text",
            outputKind: .document,
            document: MergeDocument(
                schemaVersion: "card_doc.v1",
                title: nil,
                subtitle: nil,
                blocks: legacyBlocks,
                metadata: [:]
            ),
            fragments: [],
            metadata: [:],
            latestRevision: 1,
            latestHash: "fixture-document-hash-1",
            documentJSON: documentJSON,
            presentationHash: "fixture-presentation-hash-1",
            presentation: MergeArtifactPresentation(
                schemaVersion: "merge_artifact_presentation.v1",
                tags: ["Design", "Inspiration", "Nature"],
                rate: 3
            )
        )
    }

    static func serverAdoptedArtifact(
        from artifact: MergeArtifact
    ) -> MergeArtifact {
        let serverHeading = "Server canonical revision B"
        let initialHeading = "A durable merged insight"
        let documentJSON = Data(
            String(decoding: artifact.documentJSON, as: UTF8.self)
                .replacingOccurrences(
                    of: initialHeading,
                    with: serverHeading
                )
                .utf8
        )
        let blocks = artifact.document.blocks.enumerated().map { index, block in
            guard index == 0 else { return block }
            return MergeBlock(
                id: block.id,
                type: block.type,
                content: [
                    MergeInline(
                        type: "text",
                        text: serverHeading,
                        properties: [:]
                    )
                ],
                properties: block.properties,
                children: block.children
            )
        }
        return MergeArtifact(
            artifactID: artifact.artifactID,
            jobID: artifact.jobID,
            capabilityID: artifact.capabilityID,
            outputKind: artifact.outputKind,
            document: MergeDocument(
                schemaVersion: artifact.document.schemaVersion,
                title: artifact.document.title,
                subtitle: artifact.document.subtitle,
                blocks: blocks,
                metadata: artifact.document.metadata
            ),
            fragments: artifact.fragments,
            metadata: artifact.metadata,
            latestRevision: 2,
            latestHash: "fixture-document-hash-2-server",
            documentJSON: documentJSON,
            presentationHash: "fixture-presentation-hash-2-server",
            presentation: MergeArtifactPresentation(
                schemaVersion: "merge_artifact_presentation.v1",
                tags: ["Remote", "Canonical"],
                rate: 3
            )
        )
    }
}

private actor MergeArtifactFixtureService: CoreMergeServing {
    private let initialArtifact: MergeArtifact
    private let behavior: MergeArtifactFixtureBehavior
    private let operationProbe: MergeArtifactFixtureOperationProbe
    private var currentArtifact: MergeArtifact
    private var revision: Int

    init(
        artifact: MergeArtifact,
        behavior: MergeArtifactFixtureBehavior,
        operationProbe: MergeArtifactFixtureOperationProbe
    ) {
        initialArtifact = artifact
        self.behavior = behavior
        self.operationProbe = operationProbe
        currentArtifact = artifact
        revision = artifact.latestRevision
    }

    func capabilities() async throws -> [MergeCapability] {
        [
            MergeCapability(
                capabilityID: "structured_text",
                displayName: "Structured text",
                outputKind: .document,
                blockExport: false,
                slotCommit: false,
                isEnabled: true,
                rolloutStage: "fixture"
            )
        ]
    }

    func createJob(_ request: MergeCreateRequest) async throws -> MergeJob {
        if behavior.createRejectsImageInputs {
            throw CoreMergeError.validation(code: "MERGE_IMAGE_INPUTS_UNAVAILABLE")
        }
        return try await job(id: initialArtifact.jobID)
    }

    func job(id: String) async throws -> MergeJob {
        let status: MergeJobStatus = switch behavior.recoveryCode {
        case "AI_PROCESSING_DENIED", "MEDIA_UNDERSTANDING_UNAVAILABLE": .failed
        case "TEXT_RESULT_UNCONFIRMED": .planned
        case "IMAGE_RESULT_UNCONFIRMED": .generating
        default: .artifactReady
        }
        return MergeJob(
            jobID: id,
            status: status,
            capability: "structured_text",
            selectedCapability: "structured_text",
            planScore: nil,
            artifactID: initialArtifact.artifactID,
            latestCommit: nil,
            failureStage: nil,
            errorCode: behavior.recoveryCode,
            failureReason: nil,
            pendingMedia: "src_02/unit_004"
        )
    }

    func artifact(jobID: String) async throws -> MergeArtifact {
        currentArtifact
    }

    func saveArtifact(
        jobID: String,
        request: MergeArtifactSaveRequest
    ) async throws -> MergeArtifactSaveResult {
        let callCount = await operationProbe.recordSave(request)
        if behavior.saveFailsOnceWithTimeout, callCount == 1 {
            throw CoreMergeError.timeout
        }
        if behavior.saveConflictsOnceWithRemoteLatest, callCount == 1 {
            currentArtifact = MergeArtifactFixtureFactory.serverAdoptedArtifact(
                from: initialArtifact
            )
            revision = currentArtifact.latestRevision
            if behavior.saveConflictDelayNanoseconds > 0 {
                try await Task.sleep(
                    nanoseconds: behavior.saveConflictDelayNanoseconds
                )
            }
            throw CoreMergeError.conflict(
                code: "fixture_remote_artifact_revision"
            )
        }
        revision += 1
        let result = MergeArtifactSaveResult(
            artifactID: initialArtifact.artifactID,
            revision: revision,
            documentHash: "fixture-document-hash-\(revision)",
            presentationHash: "fixture-presentation-hash-\(revision)",
            presentation: MergeArtifactPresentation(
                schemaVersion: "merge_artifact_presentation.v1",
                tags: request.tags,
                rate: 3
            )
        )
        currentArtifact = MergeArtifact(
            artifactID: currentArtifact.artifactID,
            jobID: currentArtifact.jobID,
            capabilityID: currentArtifact.capabilityID,
            outputKind: currentArtifact.outputKind,
            document: currentArtifact.document,
            fragments: currentArtifact.fragments,
            metadata: currentArtifact.metadata,
            latestRevision: result.revision,
            latestHash: result.documentHash,
            documentJSON: request.documentJSON,
            presentationHash: result.presentationHash,
            presentation: result.presentation
        )
        return result
    }

    func cancel(jobID: String) async throws -> MergeJob {
        await operationProbe.recordCancel()
        if behavior.cancelDelayNanoseconds > 0 {
            try await Task.sleep(
                nanoseconds: behavior.cancelDelayNanoseconds
            )
        }
        if behavior.cancelShouldFail {
            throw CoreMergeError.unavailable(code: "fixture_cancel_failure")
        }
        return MergeJob(
            jobID: jobID,
            status: .cancelled,
            capability: "structured_text",
            selectedCapability: "structured_text",
            planScore: nil,
            artifactID: initialArtifact.artifactID,
            latestCommit: nil,
            failureStage: nil,
            errorCode: nil,
            failureReason: nil
        )
    }

    func commit(
        jobID: String,
        request: MergeCommitRequest
    ) async throws -> MergeCommitResult {
        await operationProbe.recordCommit()
        if behavior.commitDelayNanoseconds > 0 {
            try await Task.sleep(
                nanoseconds: behavior.commitDelayNanoseconds
            )
        }
        if behavior.commitShouldFail {
            throw CoreMergeError.unavailable(code: "fixture_commit_failure")
        }
        return MergeCommitResult(
            commitID: "fixture-commit",
            status: "COMMITTED",
            targetType: "new_card",
            assetID: "fixture-accepted-card",
            versionID: "fixture-accepted-version",
            activityID: nil,
            logID: nil,
            errorCode: nil,
            backgroundMediaReference: nil
        )
    }
}

private struct MergeArtifactFixtureBehavior: Sendable {
    let createRejectsImageInputs: Bool
    let recoveryCode: String?
    let includesLossyPassthrough: Bool
    let saveFailsOnceWithTimeout: Bool
    let saveConflictsOnceWithRemoteLatest: Bool
    let saveConflictDelayNanoseconds: UInt64
    let commitDelayNanoseconds: UInt64
    let commitShouldFail: Bool
    let cancelDelayNanoseconds: UInt64
    let cancelShouldFail: Bool

    static var current: Self {
        let environment = ProcessInfo.processInfo.environment
        return Self(
            createRejectsImageInputs: environment[
                "CHORAI_UI_TEST_MERGE_REJECT_IMAGE_INPUTS"
            ] == "1",
            recoveryCode: environment["CHORAI_UI_TEST_MERGE_RECOVERY_CODE"],
            includesLossyPassthrough: environment[
                "CHORAI_UI_TEST_MERGE_LOSSY_PASSTHROUGH"
            ] == "1",
            saveFailsOnceWithTimeout: environment[
                "CHORAI_UI_TEST_MERGE_SAVE_FAILS_ONCE_TIMEOUT"
            ] == "1",
            saveConflictsOnceWithRemoteLatest: environment[
                "CHORAI_UI_TEST_MERGE_SAVE_CONFLICTS_ONCE_WITH_REMOTE"
            ] == "1",
            saveConflictDelayNanoseconds: UInt64(
                environment[
                    "CHORAI_UI_TEST_MERGE_SAVE_CONFLICT_DELAY_NANOSECONDS"
                ] ?? ""
            ) ?? 0,
            commitDelayNanoseconds: UInt64(
                environment[
                    "CHORAI_UI_TEST_MERGE_COMMIT_DELAY_NANOSECONDS"
                ] ?? ""
            ) ?? 0,
            commitShouldFail: environment[
                "CHORAI_UI_TEST_MERGE_COMMIT_SHOULD_FAIL"
            ] == "1",
            cancelDelayNanoseconds: UInt64(
                environment[
                    "CHORAI_UI_TEST_MERGE_CANCEL_DELAY_NANOSECONDS"
                ] ?? ""
            ) ?? 0,
            cancelShouldFail: environment[
                "CHORAI_UI_TEST_MERGE_CANCEL_SHOULD_FAIL"
            ] == "1"
        )
    }
}

@MainActor
private final class MergeArtifactFixtureOperationProbe: ObservableObject {
    @Published private(set) var commitCallCount = 0
    @Published private(set) var cancelCallCount = 0
    @Published private(set) var saveCallCount = 0
    @Published private(set) var retryMatchesFirstPayload = false
    @Published private(set) var retryMatchesFirstKey = false
    @Published private(set) var secondSaveUsesServerBase = false

    private var firstSaveRequest: MergeArtifactSaveRequest?

    func recordCommit() {
        commitCallCount += 1
    }

    func recordCancel() {
        cancelCallCount += 1
    }

    @discardableResult
    func recordSave(_ request: MergeArtifactSaveRequest) -> Int {
        saveCallCount += 1
        if let firstSaveRequest {
            retryMatchesFirstPayload =
                request.baseRevision == firstSaveRequest.baseRevision
                && request.baseHash == firstSaveRequest.baseHash
                && request.documentJSON == firstSaveRequest.documentJSON
                && request.tags == firstSaveRequest.tags
            retryMatchesFirstKey = request.idempotencyKey
                == firstSaveRequest.idempotencyKey
        } else {
            firstSaveRequest = request
        }
        if saveCallCount == 2 {
            secondSaveUsesServerBase = request.baseRevision == 2
                && request.baseHash == "fixture-document-hash-2-server"
        }
        return saveCallCount
    }
}

private final class MergeArtifactFixturePersistence: MergeSessionPersisting {
    private var value: MergeSessionSnapshot?

    init(snapshot: MergeSessionSnapshot? = nil) {
        value = snapshot
    }

    func snapshot(actorID: String) -> MergeSessionSnapshot? {
        value?.actorID == actorID ? value : nil
    }

    func save(_ snapshot: MergeSessionSnapshot) {
        value = snapshot
    }

    func remove(actorID: String) {
        if value?.actorID == actorID {
            value = nil
        }
    }

    func resumeMetadata(actorID: String) -> MergeResumeMetadata? {
        guard let value = snapshot(actorID: actorID) else { return nil }
        return MergeResumeMetadata(
            actorID: value.actorID,
            anchorAssetID: value.anchorAssetID,
            anchorPreview: value.anchorPreview,
            sourceCount: value.createRequest.sources.count,
            jobID: value.jobID,
            status: value.lastStatus,
            committedAssetID: value.committedAssetID
        )
    }
}
#endif

private struct MergeLifecycleAction: View {
    let systemImage: String?
    let assetImage: String?
    var title: String? = nil
    let isFilled: Bool
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let title {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 16, weight: .semibold))
                } else if let assetImage {
                    Image(assetImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                }
            }
            .foregroundStyle(ChoraiTheme.ink)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(MergeCapsuleSurface(isFilled: isFilled))
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct MergeCapsuleSurface: View {
    let isFilled: Bool

    var body: some View {
        Capsule()
            .fill(isFilled ? ChoraiTheme.selection : Color.clear)
            .choraiGlassSurface(cornerRadius: 28)
    }
}

private struct MergeSearchSurface: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 25, style: .continuous)
            .fill(ChoraiTheme.surface)
            .overlay {
                RoundedRectangle(cornerRadius: 25, style: .continuous)
                    .stroke(ChoraiTheme.separator, lineWidth: 0.8)
            }
    }
}

private struct MergeEntryLoadingView: View {
    let onBack: () -> Void

    var body: some View {
        ZStack {
            ChoraiBackground().ignoresSafeArea()
            ProgressView().tint(ChoraiTheme.accent)
            VStack {
                HStack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("merge.back")
                    Spacer()
                }
                Spacer()
            }
            .adaptiveContentGutter()
        }
        .foregroundStyle(ChoraiTheme.ink)
        .navigationBarHidden(true)
    }
}

private struct MergeEntryFailureView: View {
    let message: String
    let onBack: () -> Void
    let onRetry: () -> Void

    var body: some View {
        ZStack {
            ChoraiBackground().ignoresSafeArea()
            VStack(spacing: 20) {
                Spacer()
                Text(message)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(ChoraiTheme.secondaryInk)
                MergeLifecycleAction(
                    systemImage: nil,
                    assetImage: "menu_merge",
                    isFilled: true,
                    accessibilityLabel: "Retry Merge",
                    accessibilityIdentifier: "merge.entry.retry",
                    action: onRetry
                )
                .adaptiveContentGutter()
                Spacer()
            }
            VStack {
                HStack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("merge.back")
                    Spacer()
                }
                Spacer()
            }
            .adaptiveContentGutter()
        }
        .foregroundStyle(ChoraiTheme.ink)
        .navigationBarHidden(true)
    }
}

private extension MergeCard {
    var coreMergeSource: MergeSource {
        let rawPreview = content
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MergeSource(
            assetID: id,
            versionID: versionID,
            preview: String(rawPreview.prefix(140))
        )
    }
}
