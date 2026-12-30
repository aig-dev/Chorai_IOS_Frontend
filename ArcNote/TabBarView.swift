import SwiftUI
import Combine
import CoreFlow
import UIKit

struct TabBarView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var mergeTaskCoordinator: MergeTaskCoordinator
    @EnvironmentObject private var onboardingStore: OnboardingGuideStore
    @EnvironmentObject private var contextualTipStore: ContextualGuideTipStore
    @StateObject private var authManager = AuthManager.shared
    @StateObject private var coordinator = CoreFlowCoordinator()
    @StateObject private var keyboardLayout = KeyboardLayoutObserver()
    @State private var showPopupMenu = false
    @State private var showSideMenu = false
    @State private var currentMenuCardData: UserCard? = nil
    @State private var navigationPaths: [CoreTab: NavigationPath] = [:]
    @State private var hasRoutedInitialOnboardingState = false
    @State private var libraryCardRouteCoverageDepth = 0
    @State private var isLibrarySurfaceVisible = false
    @Binding private var pendingNoteLink: PendingNoteLink?
    @State private var shareRoute: ShareRoute?
    @State private var reportRoute: ReportRoute?
    @State private var lastSelectedTab: CoreTab = .flow

    #if DEBUG
    @State private var lastCreatedNoteID: String?
    @State private var exploreSearchSmokeInvoked = false
    @State private var exploreSearchSmokeInFlight = false
    @State private var exploreSearchSmokeCompleted = false
    @State private var exploreDetailSmokeInvoked = false
    @State private var exploreDetailSmokeInFlight = false
    @State private var selectedDetailSmokeCardId: String? = nil
    @State private var navigateToDetailSmoke = false
    @State private var detailSmokeCancellable: AnyCancellable?
    @State private var exploreDetailSmokeAutoStarted = false
    @State private var visibleExploreCardId: String? = nil
    #endif

    init(pendingNoteLink: Binding<PendingNoteLink?> = .constant(nil)) {
        _pendingNoteLink = pendingNoteLink
    }

    private func followNoteLink() {
        guard scenePhase == .active, authManager.canEnterProduct,
              let actorID = authManager.currentUser?.id, var pending = pendingNoteLink else { return }
        pendingNoteLink = nil
        guard let id = pending.take(verifiedActorID: actorID) else { return }
        showSideMenu = false
        showPopupMenu = false
        navigationPaths[coordinator.selectedTab, default: NavigationPath()].append(TabRoute.detail(id))
    }

    private enum TabRoute: Hashable {
        case spark(String)
        case detail(String)
    }

    private struct ShareRoute: Identifiable {
        let cardID: String
        var id: String { cardID }
    }

    private struct ReportRoute: Identifiable {
        let cardID: String
        var id: String { cardID }
    }

    private var onboardingSparkResumePersistence:
        UserDefaultsOnboardingSparkResumeStore
    {
        let scope = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_SPARK_SESSION_SCOPE"
        ]
        let keyPrefix = scope.map {
            "chorai.onboarding.spark.resume.\($0)"
        } ?? "chorai.onboarding.spark.resume"
        return UserDefaultsOnboardingSparkResumeStore(keyPrefix: keyPrefix)
    }

    private var sparkResumeRootSourceAssetID: String? {
        guard onboardingStore.phase == .active,
              let actorID = authManager.currentUser?.id,
              let session = onboardingStore.session,
              OnboardingGuideStore.supports(session.flowVersion) else {
            return nil
        }
        return onboardingSparkResumePersistence.metadata(
            actorID: actorID,
            sessionID: session.sessionID
        )?.rootSourceAssetID
    }

    private func syncContextualTipsWithOnboardingSession() {
        guard authManager.sessionPhase == .verified,
              let actorID = authManager.currentUser?.id,
              onboardingStore.phase == .active,
              let session = onboardingStore.session,
              OnboardingGuideStore.supports(session.flowVersion) else {
            contextualTipStore.reset()
            return
        }
        guard contextualTipStore.actorID != actorID
                || contextualTipStore.sessionID != session.sessionID else {
            return
        }
        contextualTipStore.load(
            actorID: actorID,
            sessionID: session.sessionID
        )
    }

    private func dismissContextualTipWhenLeaving(_ tab: CoreTab) {
        let onboardingState = onboardingStore.contextualTipState
        switch (tab, onboardingState) {
        case (.library, "elicit_signal"):
            contextualTipStore.dismiss(
                .libraryCreate,
                onboardingState: onboardingState,
                targetIsVisible: true
            )
        case (.flow, "product_curator_intro"),
             (.flow, "product_explore_card"):
            contextualTipStore.dismiss(
                .flowCard,
                onboardingState: onboardingState,
                targetIsVisible: true
            )
        case (.flow, "product_spark_intro"):
            contextualTipStore.dismiss(
                .flowSpark,
                onboardingState: onboardingState,
                targetIsVisible: true
            )
        case (.flow, "product_spark_results"),
             (.flow, "product_save_material"):
            contextualTipStore.dismiss(
                .sparkResume,
                onboardingState: onboardingState,
                targetIsVisible:
                    OnboardingSparkContinuationPolicy.shouldShowResumeTip(
                        onboardingState: onboardingState,
                        resumeRootSourceAssetID: sparkResumeRootSourceAssetID
                    )
            )
        case (.library, "product_merge_intro"):
            contextualTipStore.dismiss(
                .libraryMergeEntry,
                onboardingState: onboardingState,
                targetIsVisible: true
            )
        case (.library, "product_merge_preview"):
            contextualTipStore.dismiss(
                .mergeResume,
                onboardingState: onboardingState,
                targetIsVisible: !mergeTaskCoordinator.summaries.isEmpty
            )
        default:
            break
        }
    }

    #if DEBUG
    private var onboardingPhaseLabel: String {
        switch onboardingStore.phase {
        case .idle: return "idle"
        case .loading: return "loading"
        case .active: return "active"
        case .completed: return "completed"
        case .skipped: return "skipped"
        case .deferred(let flowVersion): return "deferred:\(flowVersion)"
        case .unavailable: return "unavailable"
        }
    }
    #endif

    private func routeInitialOnboardingState() {
        syncContextualTipsWithOnboardingSession()
        guard !hasRoutedInitialOnboardingState, allowsCommunityTabs,
              onboardingStore.phase == .active,
              let state = onboardingStore.contextualTipState,
              OnboardingGuideNavigationDirective.forState(state) != nil else {
            return
        }
        hasRoutedInitialOnboardingState = true
        applyOnboardingNavigation(for: state)
    }

    private func applyOnboardingNavigation(for state: String?) {
        guard onboardingStore.phase == .active,
              let state,
              let directive = OnboardingGuideNavigationDirective.forState(
                state
              ) else {
            return
        }
        DispatchQueue.main.async {
            guard onboardingStore.contextualTipState == state else { return }
            if directive.clearsNavigationPath {
                clearTabNavigationPaths()
            }

            switch directive.destination {
            case .library:
                coordinator.selectedTab = .library
            case .flow:
                coordinator.selectedTab = .flow
            }
        }
    }

    #if DEBUG
    private var activeScreenAutomationAnchor: some View {
        let identifier: String
        let label: String

        switch coordinator.selectedTab {
        case .library:
            identifier = "screen.home.content"
            label = "Library screen"
        case .chat:
            identifier = "screen.chat.content"
            label = "Chat screen"
        case .flow:
            identifier = "screen.flow.content"
            label = "Flow screen"
        }

        return Text(label)
            .font(.system(size: 1))
            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
            .frame(width: 1, height: 1)
            .accessibilityIdentifier(identifier)
    }

    private func submitExploreSearchSmoke() {
        print("Explore search smoke invoked")
        exploreSearchSmokeInvoked = true
        exploreSearchSmokeCompleted = false
        exploreSearchSmokeInFlight = true

        ExploreSearchManager.shared.searchCards(query: "go api ui smoke unlikely result") { _ in
            DispatchQueue.main.async {
                print("Explore search smoke completed")
                exploreSearchSmokeInFlight = false
                exploreSearchSmokeCompleted = true
            }
        }
    }

    private func openExploreRecommendedDetailSmoke() {
        print("Explore detail smoke invoked")
        exploreDetailSmokeInvoked = true
        exploreDetailSmokeInFlight = true
        selectedDetailSmokeCardId = nil
        navigateToDetailSmoke = false

        if let requestedCardId = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_DETAIL_CARD_ID"],
           !requestedCardId.isEmpty {
            exploreDetailSmokeInFlight = false
            selectedDetailSmokeCardId = requestedCardId
            navigateToDetailSmoke = true
            return
        }

        detailSmokeCancellable = NetworkManager.shared
            .getRecommendedCards(limit: 1)
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { completion in
                    exploreDetailSmokeInFlight = false
                    if case .failure(let error) = completion {
                        print("Explore detail smoke failed: \(error.localizedDescription)")
                    }
                },
                receiveValue: { response in
                    guard let card = response.data.first else {
                        print("Explore detail smoke has no recommended card")
                        return
                    }

                    selectedDetailSmokeCardId = card.id
                    navigateToDetailSmoke = true
                }
            )
    }

    private func startExploreDetailSmokeIfRequested() {
        guard !exploreDetailSmokeAutoStarted,
              ProcessInfo.processInfo.arguments.contains("--ui-test-open-recommended-detail") else {
            return
        }

        exploreDetailSmokeAutoStarted = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            coordinator.selectedTab = .flow
            openExploreRecommendedDetailSmoke()
        }
    }
    #endif

    // MARK: - My Notes 点击处理
    private func onMyNotesTapped() {
        coordinator.openLibrary(scope: .notes)
        closeAllPopups()
    }
    
    // MARK: - Favorites 点击处理
    private func onFavoritesTapped() {
        coordinator.openLibrary(scope: .collect)
        closeAllPopups()
    }
    
    // MARK: - 关闭所有 Popup
    private func closeAllPopups() {
        // 关闭 popup 菜单
        showPopupMenu = false
        
        // 关闭侧边菜单
        showSideMenu = false
        
        // 发送通知关闭所有 popup
        NotificationCenter.default.post(
            name: NSNotification.Name("CloseAllPopups"),
            object: nil
        )
        
        print("已关闭所有 popup")
    }

    private func handleNoteCreated(cardID: String, content: String) {
        #if DEBUG
        lastCreatedNoteID = cardID
        #endif
        coordinator.noteCreated()
    }

    private func handleSparkRequested(proposedCardID: String) {
        let onboardingState = onboardingStore.contextualTipState
        let existingResumeRoot = sparkResumeRootSourceAssetID
        guard let rootSourceAssetID = OnboardingSparkContinuationPolicy
            .requestedRootSourceAssetID(
                onboardingState: onboardingState,
                proposedCardID: proposedCardID,
                resumeRootSourceAssetID: existingResumeRoot
            ) else {
            return
        }

        if OnboardingSparkContinuationPolicy.shouldRememberRoot(for: onboardingState),
           existingResumeRoot == nil,
           let actorID = authManager.currentUser?.id,
           let session = onboardingStore.session {
            onboardingSparkResumePersistence.save(
                OnboardingSparkResumeMetadata(
                    actorID: actorID,
                    sessionID: session.sessionID,
                    rootSourceAssetID: rootSourceAssetID
                )
            )
        }

        navigationPaths[coordinator.selectedTab, default: NavigationPath()]
            .append(TabRoute.spark(rootSourceAssetID))
    }

    private func pruneSparkResumeMetadataIfNeeded(for state: String?) {
        guard let state,
              !OnboardingSparkContinuationPolicy.shouldRememberRoot(for: state),
              let actorID = authManager.currentUser?.id,
              let session = onboardingStore.session,
              OnboardingGuideStore.supports(session.flowVersion) else {
            return
        }
        onboardingSparkResumePersistence.remove(
            actorID: actorID,
            sessionID: session.sessionID
        )
    }

    private func handleLibraryCardRouteDismissed(
        _: CardNavigationDismissal
    ) {}

    private func handleLibraryCardRoutePresentationChanged(
        _ isPresented: Bool
    ) {
        isLibrarySurfaceVisible = false
        if isPresented {
            libraryCardRouteCoverageDepth += 1
        } else {
            libraryCardRouteCoverageDepth = max(
                0,
                libraryCardRouteCoverageDepth - 1
            )
        }
    }

    private func handleLibrarySurfaceVisibilityChanged(_ isVisible: Bool) {
        isLibrarySurfaceVisible = isVisible
        if isVisible {
            recordLibraryViewedIfVisible()
        }
    }

    private var isLibraryCovered: Bool {
        isTabBarCovered || showSideMenu
    }

    private var isTabBarCovered: Bool {
        mergeTaskCoordinator.presentation != nil
            || libraryCardRouteCoverageDepth > 0
            || shareRoute != nil
            || reportRoute != nil
    }

    private var isOnboardingLibrarySurfaceActive: Bool {
        (onboardingStore.contextualTipState == "product_library_intro"
            || onboardingStore.contextualTipState == "library_memory")
            && coordinator.selectedTab == .library
            && !isLibraryCovered
    }

    private func recordLibraryViewedIfVisible() {
        guard OnboardingGuideLibraryVisibilityPolicy
            .shouldRecordLibraryViewed(
                onboardingState: onboardingStore.contextualTipState,
                isLibrarySelected: coordinator.selectedTab == .library,
                isLibrarySurfaceVisible: isLibrarySurfaceVisible,
                isLibraryCovered: isLibraryCovered
            ) else {
            return
        }
        onboardingStore.receive(.libraryViewed)
    }

    private func navigationPath(for tab: CoreTab) -> Binding<NavigationPath> {
        Binding(
            get: { navigationPaths[tab] ?? NavigationPath() },
            set: { navigationPaths[tab] = $0 }
        )
    }

    private func clearTabNavigationPaths() {
        navigationPaths.removeAll()
    }

    private func tabNavigationRoot<Content: View>(
        _ tab: CoreTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationStack(path: navigationPath(for: tab)) {
            ZStack {
                content()
                // Keep the sidebar's existing destinations in the presenting tab.
                // Inactive tabs must not also load a hidden copy of the drawer.
                if coordinator.selectedTab == tab {
                    SideMenuView(
                        isPresented: $showSideMenu,
                        onMyNotesTapped: onMyNotesTapped,
                        onFavoritesTapped: onFavoritesTapped
                    )
                }
            }
            .popupMenu(
                isPresented: Binding(
                    get: { coordinator.selectedTab == tab && showPopupMenu },
                    set: { showPopupMenu = $0 }
                ),
                layout: .grid2x2,
                cardData: currentMenuCardData
            )
            // Let pushed destinations own their tab visibility. Forcing visible
            // here also kept the reader's tab bar visible despite its hidden rule.
            .toolbar(isTabBarCovered || keyboardLayout.isVisible ? .hidden : .automatic, for: .tabBar)
            #if DEBUG
            .navigationDestination(isPresented: Binding(
                    get: { coordinator.selectedTab == tab && navigateToDetailSmoke },
                    set: { navigateToDetailSmoke = $0 }
                )) {
                if let cardId = selectedDetailSmokeCardId {
                    DetailView(cardId: cardId)
                        .toolbar(.hidden, for: .tabBar)
                        .environmentObject(mergeTaskCoordinator)
                        .environment(
                            \.cardNavigationMergeCoordinator,
                            mergeTaskCoordinator
                        )
                } else {
                    EmptyView()
                }
            }
            #endif
            .navigationDestination(for: TabRoute.self) { route in
                switch route {
                case .spark(let cardId):
                    if let actorID = AuthManager.shared.currentUser?.id {
                        let sessionID = onboardingStore.session?.sessionID
                        let resume = onboardingSparkResumePersistence
                        SparkContinuationView(
                            cardID: cardId,
                            actorID: actorID,
                            onboardingStore: onboardingStore,
                            contextualTipStore: contextualTipStore,
                            onUnavailableRoot: {
                                guard let sessionID else { return }
                                resume.removeIfMatching(actorID: actorID, sessionID: sessionID, rootSourceAssetID: cardId)
                            }
                        )
                        .toolbar(.hidden, for: .tabBar)
                    } else {
                        EmptyView()
                    }
                case .detail(let cardId):
                    DetailView(cardId: cardId)
                        .toolbar(.hidden, for: .tabBar)
                        .environmentObject(mergeTaskCoordinator)
                        .environment(
                            \.cardNavigationMergeCoordinator,
                            mergeTaskCoordinator
                        )
                }
            }
        }
    }

    private var allowsCommunityTabs: Bool {
        #if DEBUG
        if LocalDevelopmentPreview.isEnabled { return true }
        #endif
        return authManager.canEnterProduct
    }

    var body: some View {
        ZStack {
            
            // 主要内容区域 - 全屏显示
            TabView(selection: Binding(get: { coordinator.selectedTab }, set: { tab in
                if tab == .library || allowsCommunityTabs { coordinator.selectedTab = tab }
            })) {
                // Explore 页面
                tabNavigationRoot(.flow) {
                ExploreView(
                    showSideMenu: $showSideMenu,
                    onSpark: { cardId in
                        handleSparkRequested(proposedCardID: cardId)
                    },
                    onFlowCardVisible: { assetID in
                        onboardingStore.receive(.flowViewed)
                    },
                    onFlowCardSaved: { assetID in
                        onboardingStore.receive(.flowCardSaved(assetID: assetID))
                    },
                    onFlowCardDismissed: { assetID in
                        onboardingStore.receive(.flowCardDismissed(assetID: assetID))
                    },
                    onboardingStore: onboardingStore,
                    contextualTipStore: contextualTipStore,
                    sparkResumeRootSourceAssetID: sparkResumeRootSourceAssetID
                )
                }
                .tabItem { Label("Curator", systemImage: "safari").accessibilityIdentifier("tab.flow") }
                .tag(CoreTab.flow)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                .background(ChoraiTheme.background)
                
                // Home 页面
                tabNavigationRoot(.library) {
                HomeView(
                    showSideMenu: $showSideMenu,
                    refreshID: coordinator.libraryRefreshID,
                    committedCardID: coordinator.lastMergedCardID,
                    librarySelectionRequest: coordinator.librarySelectionRequest,
                    onboardingStore: onboardingStore,
                    contextualTipStore: contextualTipStore,
                    isOnboardingLibrarySurfaceActive:
                        isOnboardingLibrarySurfaceActive,
                    onNoteCreated: handleNoteCreated,
                    onCardRouteDismissed: handleLibraryCardRouteDismissed,
                    onCardRoutePresentationChanged:
                        handleLibraryCardRoutePresentationChanged,
                    onLibrarySurfaceVisibilityChanged:
                        handleLibrarySurfaceVisibilityChanged
                )
                }
                    .tabItem { Label("Library", systemImage: "square.stack").accessibilityIdentifier("tab.library") }
                .tag(CoreTab.library)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                .background(ChoraiTheme.background)
                
                // Chat 页面
                tabNavigationRoot(.chat) {
                ChatView(
                    showSideMenu: $showSideMenu,
                    onExplore: { coordinator.selectedTab = .flow }
                )
                }
                    .tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right").accessibilityIdentifier("tab.chat") }
                .tag(CoreTab.chat)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                .background(ChoraiTheme.background)
            }

            .frame(maxWidth: .infinity, maxHeight: .infinity)

                .background(ChoraiTheme.background)
            .onAppear {
                #if DEBUG
                startExploreDetailSmokeIfRequested()
                #endif
            }
            .onChange(of: coordinator.selectedTab) { selectedTab in
                if selectedTab != lastSelectedTab {
                    dismissContextualTipWhenLeaving(lastSelectedTab)
                    lastSelectedTab = selectedTab
                }
                isLibrarySurfaceVisible = false
                // 切换 tab 时关闭所有 popup
                closeAllPopups()
            }

            #if DEBUG
            activeScreenAutomationAnchor
            VStack(alignment: .leading, spacing: 1) {
                Text(onboardingPhaseLabel)
                    .accessibilityIdentifier("onboarding.phase")
                Text(onboardingStore.session?.state ?? "none")
                    .accessibilityIdentifier("onboarding.state")
                Text(onboardingStore.session?.sessionID ?? "none")
                    .accessibilityIdentifier("onboarding.session.id")
                Text(String(onboardingStore.session?.flowVersion ?? 0))
                    .accessibilityIdentifier("onboarding.flow.version")
            }
            .font(.system(size: 1))
            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
            .frame(width: 1, height: 1)
            if coordinator.selectedTab == .flow {
                VStack(alignment: .leading, spacing: 4) {
                    if let proposedCardID = ProcessInfo.processInfo.environment[
                        "CHORAI_UI_TEST_ONBOARDING_SPARK_RESUME_PROPOSED_CARD_ID"
                    ], !proposedCardID.isEmpty {
                        Button(action: {
                            handleSparkRequested(
                                proposedCardID: proposedCardID
                            )
                        }) {
                            Color.white.opacity(0.01)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Resume onboarding Spark")
                        .accessibilityIdentifier(
                            "onboarding.spark.resume.test-hook"
                        )
                    }

                    Button(action: {
                        submitExploreSearchSmoke()
                    }) {
                        Color.white.opacity(0.01)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Explore search smoke")
                    .accessibilityIdentifier("explore.search")

                    Button(action: {
                        openExploreRecommendedDetailSmoke()
                    }) {
                        Color.white.opacity(0.01)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Explore detail smoke")
                    .accessibilityIdentifier("explore.card-detail")

                    if exploreSearchSmokeInvoked {
                        Text("Explore search invoked")
                            .font(.system(size: 1))
                            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("explore.search.invoked")
                    }

                    if exploreSearchSmokeInFlight {
                        Text("Explore search loading")
                            .font(.system(size: 1))
                            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("explore.search.loading")
                    }

                    if exploreSearchSmokeCompleted {
                        Text("Explore search completed")
                            .font(.system(size: 1))
                            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("explore.search.completed")
                    }

                    if exploreDetailSmokeInvoked {
                        Text("Explore detail invoked")
                            .font(.system(size: 1))
                            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("explore.card-detail.invoked")
                    }

                    if exploreDetailSmokeInFlight {
                        Text("Explore detail loading")
                            .font(.system(size: 1))
                            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("explore.card-detail.loading")
                    }

                    if let visibleExploreCardId {
                        Text(visibleExploreCardId)
                            .font(.system(size: 1))
                            .foregroundColor(ChoraiTheme.ink.opacity(0.01))
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("explore.visible-card.id")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 90)
                .padding(.leading, 8)
            }
            #endif

            // 全局弹窗 - 最顶层
            // 使用 modifier 方式，不需要额外的 if 语句
            
        }
        .tint(ChoraiTheme.accent)
        .safeAreaInset(edge: .top, spacing: 0) {
            if allowsCommunityTabs, onboardingStore.phase == .active, let session = onboardingStore.session {
                ActiveGuideBanner(
                    guide: onboardingStore,
                    session: session,
                    hasSparkRoot: sparkResumeRootSourceAssetID != nil,
                    returnToLibrary: {
                        clearTabNavigationPaths()
                        coordinator.selectedTab = .library
                        onboardingStore.activate("spark.exit_home")
                    }
                )
                .id(session.sessionID)
            } else if allowsCommunityTabs, onboardingStore.phase == .unavailable {
                Button("Guide unavailable · Retry", action: onboardingStore.retryPendingEvidence)
                    .font(.footnote)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("onboarding.retry")
            }
        }
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                #if DEBUG
                if let cardID = lastCreatedNoteID {
                    Text(cardID)
                        .font(.system(size: 1))
                        .foregroundStyle(ChoraiTheme.ink.opacity(0.01))
                        .frame(width: 1, height: 1)
                        .accessibilityIdentifier("note.created-card-id")
                    if ProcessInfo.processInfo.arguments.contains("--ui-test-ordinary-note-binding") {
                        AcknowledgedCreatedNote(localID: cardID)
                    }
                }

                if let cardID = coordinator.lastMergedCardID {
                    Text(cardID)
                        .font(.system(size: 1))
                        .foregroundStyle(ChoraiTheme.ink.opacity(0.01))
                        .frame(width: 1, height: 1)
                        .accessibilityIdentifier("merge.committed-card-id")
                }
                #endif

            }
            .padding(.top, 112)
        }
        .environment(\.cardNavigationOnboardingStore, onboardingStore)
        .environment(\.cardNavigationContextualTipStore, contextualTipStore)
        .environment(
            \.cardNavigationRoutePresentationChanged,
            { handleLibraryCardRoutePresentationChanged($0) }
        )
        .sheet(item: $shareRoute) { route in
            ShareCardView(cardID: route.cardID)
        }
        .sheet(item: $reportRoute) { route in
            ContentReportView(targetType: .asset, targetID: route.cardID)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSNotification.Name("ShowCardShare")
            )
        ) { notification in
            guard let cardID = notification.userInfo?["cardId"] as? String,
                  !cardID.isEmpty else { return }
            shareRoute = ShareRoute(cardID: cardID)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSNotification.Name("ShowContentReport")
            )
        ) { notification in
            guard let cardID = notification.userInfo?["cardId"] as? String,
                  !cardID.isEmpty else { return }
            reportRoute = ReportRoute(cardID: cardID)
        }
        .onChange(of: authManager.currentUser?.id) { _ in
            hasRoutedInitialOnboardingState = false
            libraryCardRouteCoverageDepth = 0
            isLibrarySurfaceVisible = false
        }
        .onChange(of: pendingNoteLink) { _ in followNoteLink() }
        .onChange(of: scenePhase) { _ in followNoteLink() }
        .onChange(of: allowsCommunityTabs) { allowed in
            if allowed { followNoteLink() }
            if !allowed { coordinator.selectedTab = .library }
        }
        .onChange(of: onboardingStore.phase) { _ in
            routeInitialOnboardingState()
        }
        .onChange(of: onboardingStore.session?.state) { state in
            isLibrarySurfaceVisible = false
            pruneSparkResumeMetadataIfNeeded(for: state)
            applyOnboardingNavigation(for: state)
        }
        .onChange(of: onboardingStore.session?.sessionID) { _ in
            isLibrarySurfaceVisible = false
            syncContextualTipsWithOnboardingSession()
        }
        .onChange(of: mergeTaskCoordinator.presentation) { _ in
            isLibrarySurfaceVisible = false
        }
        .onChange(of: mergeTaskCoordinator.completionEventJobID) { jobID in
            guard jobID != nil, scenePhase == .active else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        .onChange(of: mergeTaskCoordinator.committedCardIntent) { intent in
            guard let intent else { return }
            mergeTaskCoordinator.minimize()
            onboardingStore.receive(.mergeCommitted(assetID: intent.assetID))
            coordinator.mergeCompleted(cardID: intent.assetID)
            clearTabNavigationPaths()
            onMyNotesTapped()
            mergeTaskCoordinator.acknowledgeCommittedCardIntent(
                jobID: intent.jobID
            )
        }
        .onChange(of: showSideMenu) { isPresented in
            isLibrarySurfaceVisible = false
            if isPresented {
                dismissContextualTipWhenLeaving(coordinator.selectedTab)
            }
        }
        .onChange(of: shareRoute?.id) { _ in
            isLibrarySurfaceVisible = false
        }
        .onChange(of: reportRoute?.id) { _ in
            isLibrarySurfaceVisible = false
        }
        .onAppear {
            if !allowsCommunityTabs { coordinator.selectedTab = .library }
            lastSelectedTab = coordinator.selectedTab
            routeInitialOnboardingState()
            followNoteLink()
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExploreVisibleRecommendedCardChanged"))) { notification in
            visibleExploreCardId = notification.userInfo?["cardId"] as? String
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowCardMenu"))) { notification in
            if let userInfo = notification.userInfo,
               let cardData = userInfo["cardData"] as? UserCard {
                currentMenuCardData = cardData
                // 显示菜单
                showPopupMenu = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToHome"))) { _ in
            clearTabNavigationPaths()
            coordinator.selectedTab = .library
            // 关闭所有 popup
            closeAllPopups()
        }
        .environmentObject(mergeTaskCoordinator)
        .environment(
            \.cardNavigationMergeCoordinator,
            mergeTaskCoordinator
        )
    }
}



@MainActor
private struct ActiveGuideBanner: View {
    @ObservedObject var guide: OnboardingGuideStore
    let session: OnboardingGuideSession
    let hasSparkRoot: Bool
    let returnToLibrary: () -> Void
    @State private var expanded = false

    private var prompt: String {
        if guide.lastError == .rejected {
            if session.state == "build_ignite" {
                return "Couldn’t finish the guide. Retry or skip the guide."
            }
            return session.state == "elicit_signal"
                ? "This note is saved. Try another note or skip the guide."
                : "This step didn’t go through. Try the action again or skip the guide."
        }
        if ["chat_attach", "chat_send"].contains(session.state) {
            return "Continue this step on the web, or skip the guide here."
        }
        if session.state == "spark_exit_home" { return "Return to Library to continue." }
        if OnboardingSparkContinuationPolicy.shouldRememberRoot(for: session.state), !hasSparkRoot,
           session.state != "product_explore_card", session.state != "spark_start", session.state != "product_spark_intro" {
            return "No saved Spark here. Tap Spark on an Explore card to start a new chain."
        }
        if session.state == "editor_atmosphere" || session.state == "editor_atmosphere_select" {
            return "Open a new note in Library and choose an atmosphere in the editor."
        }
        if session.state == "spark_history_node" {
            return "Tap an earlier Spark in the chain. If there’s only one, tap Continue Spark first."
        }
        if session.state == "editor_content" { return "Write a note in Library, then tap Continue." }
        if session.state == "editor_save" { return "Create a note in Library and save it to continue." }
        if session.state == "merge_select_card" {
            return "Open Merge from a Library card’s menu, then select one more card."
        }
        if session.state == "merge_submit" {
            return "Open Merge from a Library card’s menu, choose another card and tap Merge."
        }
        return session.flowVersion == 2 ? session.scene.text : "Chora guide"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                Button { expanded.toggle() } label: {
                    Text(prompt)
                        .multilineTextAlignment(.leading)
                        .lineLimit(expanded ? 7 : 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(ChoraiTheme.ink)
                }
                .accessibilityHint("Expand or collapse guide")
                if guide.isSending { ProgressView().controlSize(.small) }
                Button("Skip guide", action: guide.skip)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("onboarding.skip")
            }
            if guide.canRetryGuideRequest,
               session.flowVersion == 2 || session.state == "build_ignite" {
                Button(session.state == "build_ignite" ? "Retry finishing" : "Connection paused · Retry",
                       action: guide.retryPendingEvidence)
                    .accessibilityIdentifier("onboarding.retry")
            }
            if session.flowVersion == 2 {
                if session.state == "opening_domains" {
                    GuideInterests(guide: guide)
                } else if session.state == "spark_exit_home" {
                    Button("Return to Library", action: returnToLibrary)
                        .disabled(guide.isSending)
                } else if !session.scene.choices.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(session.scene.choices, id: \.id) { choice in
                                Button(choice.label) { guide.choose(choice.id) }
                                    .buttonStyle(.bordered)
                                    .disabled(guide.isSending)
                                    .accessibilityIdentifier("onboarding.choice.\(choice.id)")
                            }
                        }
                    }
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .background(.regularMaterial)
        .onChange(of: session.state) { _ in expanded = false }
    }
}

private struct GuideInterests: View {
    @ObservedObject var guide: OnboardingGuideStore
    @State private var saved: [String] = []
    @State private var showingSelection = false
    @State private var selectionRevision = 0

    var body: some View {
        VStack(alignment: .leading) {
            if !saved.isEmpty {
                Button("Use \(saved.prefix(3).joined(separator: ", "))") { guide.submitInterests(saved) }
            }
            HStack(spacing: 20) {
                Button("Choose interests") { showingSelection = true }
                Button("Skip interests") { guide.submitInterests([]) }
                    .accessibilityIdentifier("onboarding.interests.skip")
            }
            .frame(minHeight: 44)
        }
        .disabled(guide.isSending)
        .task {
            let revision = selectionRevision
            guard !guide.isSending,
                  let values = try? await NetworkCoreInterestSelectionService().fetchSelection(),
                  !Task.isCancelled, !showingSelection, selectionRevision == revision else { return }
            saved = values
        }
        .sheet(isPresented: $showingSelection) {
            NavigationStack {
                ChooseInterestsView(onSelection: { domains in
                    selectionRevision += 1
                    if !domains.isEmpty { saved = domains }
                    guide.submitInterests(domains)
                }, onComplete: { showingSelection = false })
            }
        }
    }
}

@MainActor
private struct TabBarMergePortalPreview: View {
    @StateObject private var anchorStore = MergeTaskRailAnchorStore()

    var body: some View {
        TabBarView()
            .globalMergeTaskPortal(anchorStore: anchorStore)
    }
}

#Preview {
    TabBarMergePortalPreview()
}

#if DEBUG
private struct AcknowledgedCreatedNote: View {
    let localID: String
    @ObservedObject private var library = LocalNotesController.shared.library
    @ObservedObject private var auth = AuthManager.shared

    var body: some View {
        if localID.hasPrefix("local-note:"), let scope = library.scope, scope == auth.currentNoteScope,
           let serverID = LocalNotesController.shared.cloudAssetID(for: localID) {
            Text(verbatim: serverID)
                .font(.system(size: 1))
                .foregroundStyle(ChoraiTheme.ink.opacity(0.01))
                .frame(width: 1, height: 1)
                .accessibilityIdentifier("note.created-ack|\(scope.actorID)|\(scope.environmentID)|\(localID)")
        }
    }
}
#endif
