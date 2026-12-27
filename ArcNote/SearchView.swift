import Combine
import CoreFlow
import SwiftUI

struct LibrarySearchCard: Identifiable {
    let source: UserAllCard
    let card: UserCard
    let sortKey: LibrarySearchSortKey

    init(source: UserAllCard, parseDate: (String) -> Date?) {
        self.source = source
        card = source.libraryUserCard
        sortKey = LibrarySearchSortKey(
            id: source.id, rate: source.rate,
            createdAt: source.createdAt, updatedAt: source.updatedAt,
            parseDate: parseDate
        )
    }

    var id: String { card.id }
    var author: UserAllCardAuthor? { source.author }
}

@MainActor
final class LibrarySearchManager: ObservableObject {
    typealias SearchRequest = @MainActor (
        _ query: String,
        _ scope: LibrarySearchScope
    ) -> AnyPublisher<[UserAllCard], NetworkError>

    @Published private(set) var results: [LibrarySearchCard] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: NetworkError?

    private var rawResults: [LibrarySearchCard] = []
    private var requestCancellable: AnyCancellable?
    private var request = LibrarySearchRequest()
    private let searchRequest: SearchRequest?
    private struct OwnedQuery {
        let id: UUID
        let query: String
        let session: UInt64
        let owner: String
        let sort: LibrarySortOption
    }
    private var owned: OwnedQuery?
    private var nextPage: Int?
    @Published private(set) var matchCount: Int?
    var total: Int { matchCount ?? results.count }
    private static let preparationQueue = DispatchQueue(label: "chorai.library-search.prepare", qos: .userInitiated)

    init(searchRequest: SearchRequest? = nil) {
        self.searchRequest = searchRequest
    }

    private func searchSelection(_ query: String, _ scope: LibrarySearchScope) -> AnyPublisher<[UserAllCard], NetworkError> {
        if let searchRequest { return searchRequest(query, scope) }
        return NetworkManager.shared.getUserAllCards(
                searchType: scope.apiSearchType,
                search: query,
                limit: 200
            )
            .map { $0.data.favoritedCards }
            .eraseToAnyPublisher()
    }

    func search(
        query: String,
        scope: LibrarySearchScope,
        sort: LibrarySortOption
    ) {
        clear()
        let requestID = request.begin(sort: sort)
        if scope == .notes && searchRequest == nil {
            guard let session = AuthManager.shared.cardReadSession, let owner = AuthManager.shared.currentUser?.id else {
                error = .unauthorized
                return
            }
            let submitted = OwnedQuery(id: requestID, query: query, session: session, owner: owner, sort: sort)
            owned = submitted
            load(submitted, page: 1)
            return
        }
        isLoading = true
        requestCancellable = searchSelection(query, scope)
        .receive(on: Self.preparationQueue)
        .map { @Sendable cards in
            let parseDate = LibrarySearchSortKey.makeDateParser()
            return cards.map { LibrarySearchCard(source: $0, parseDate: parseDate) }
        }
        .receive(on: DispatchQueue.main)
        .sink(
            receiveCompletion: { [weak self] completion in
                guard let self,
                      self.request.sort(for: requestID) != nil else {
                    return
                }
                self.isLoading = false
                if case let .failure(error) = completion {
                    self.error = error
                }
            },
            receiveValue: { [weak self] cards in
                guard let self,
                      let sort = self.request.sort(for: requestID) else {
                    return
                }

                self.rawResults = cards
                self.applySort(sort)
            }
        )
    }

    func loadMore(ifLast id: String) {
        guard !isLoading, error == nil, results.last?.id == id, let owned, let nextPage else { return }
        load(owned, page: nextPage)
    }

    func retryPage() {
        guard !isLoading, error != nil, let owned, let nextPage else { return }
        load(owned, page: nextPage)
    }

    private func isCurrent(_ query: OwnedQuery) -> Bool {
        AuthManager.shared.cardReadSession == query.session && AuthManager.shared.currentUser?.id == query.owner
    }

    private func canRetryPage(_ failure: NetworkError) -> Bool {
        switch failure {
        case .timeout, .networkError: return true
        default:
            guard let status = failure.cardReadStatus else { return false }
            return status == 408 || status == 429 || (500..<600).contains(status)
        }
    }

    private func load(_ submitted: OwnedQuery, page: Int) {
        guard isCurrent(submitted) else { clear(); error = .unauthorized; return }
        error = nil
        isLoading = true
        nextPage = nil
        requestCancellable = NetworkManager.shared.getOwnedLibraryPage(
            owner: submitted.owner, session: submitted.session, query: submitted.query,
            page: page, sort: submitted.sort.descriptor
        )
        .receive(on: Self.preparationQueue)
        .map { @Sendable response in
            let parseDate = LibrarySearchSortKey.makeDateParser()
            return (response.success, response.meta, response.data.map { LibrarySearchCard(source: $0, parseDate: parseDate) })
        }
        .receive(on: DispatchQueue.main)
        .sink(receiveCompletion: { [weak self] completion in
            guard let self, self.owned?.id == submitted.id else { return }
            self.isLoading = false
            if case let .failure(error) = completion {
                if self.isCurrent(submitted), page > 1, !self.results.isEmpty, self.canRetryPage(error) {
                    self.nextPage = page
                } else {
                    self.clear()
                }
                self.error = error
            }
        }, receiveValue: { [weak self] success, meta, cards in
            guard let self, self.owned?.id == submitted.id else { return }
            guard self.isCurrent(submitted) else { self.clear(); return }
            guard success, meta.page == page, (1...100).contains(meta.perPage),
                  cards.count <= meta.perPage, meta.total >= cards.count,
                  cards.allSatisfy({ $0.source.ownerActorId == submitted.owner && $0.source.isOwner != false }) else {
                self.clear()
                self.error = .decodingError
                return
            }
            // Keep the server's global ordering (including pins) across page boundaries.
            var seen = Set(self.results.map(\.id))
            let fresh = cards.filter { seen.insert($0.id).inserted }
            if !fresh.isEmpty && page <= (meta.total - 1) / meta.perPage {
                self.nextPage = page + 1
            }
            self.matchCount = meta.total
            self.results.append(contentsOf: fresh)
        })
    }

    func applySort(_ sort: LibrarySortOption) {
        if let owned {
            if sort != owned.sort { search(query: owned.query, scope: .notes, sort: sort) }
            return
        }
        request.selectSort(sort)
        let descriptor = sort.descriptor
        results = rawResults.sorted { lhs, rhs in
            lhs.sortKey.precedes(rhs.sortKey, by: descriptor)
        }
    }

    func clear() {
        requestCancellable?.cancel()
        requestCancellable = nil
        request.clear()
        owned = nil
        nextPage = nil
        matchCount = nil
        rawResults = []
        results = []
        error = nil
        isLoading = false
    }

    func remove(cardID: String) {
        rawResults.removeAll { $0.id == cardID }
        if let owned {
            search(query: owned.query, scope: .notes, sort: owned.sort)
            return
        }
        results.removeAll { $0.id == cardID }
    }
}

struct LibrarySearchResultsView: View {
    let scope: LibrarySearchScope
    @ObservedObject var manager: LibrarySearchManager
    @ObservedObject var cardsManager: HomeCardsManager
    let query: String
    let onShowMenu: (LibrarySearchCard) -> Void
    let onCardTap: (String) -> Void
    let onAvatarTap: (String) -> Void
    let onUnfavorite: (String) -> Void
    let onRetry: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                resultSummary

                if manager.isLoading && manager.results.isEmpty {
                    loadingState
                } else if let error = manager.error,
                          manager.results.isEmpty {
                    errorState(error)
                } else if manager.results.isEmpty {
                    emptyState
                } else {
                    ForEach(manager.results) { result in
                        resultCard(result)
                            .onAppear { manager.loadMore(ifLast: result.id) }
                    }
                    if manager.error != nil {
                        VStack(spacing: 4) {
                            Text("Couldn’t load more notes.")
                                .font(.footnote)
                                .foregroundStyle(ChoraiTheme.secondaryInk)
                            Button("Try Again", action: manager.retryPage)
                                .frame(minWidth: 120, minHeight: 44)
                                .accessibilityIdentifier("home.search.retry")
                        }
                    }
                }
            }
            .adaptiveContentGutter()
            .padding(.top, 20)
            .padding(.bottom, 120)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.search.results")
    }

    private var resultSummary: some View {
        HStack(spacing: 8) {
            Text(manager.isLoading ? "Searching…" : resultCountLabel)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChoraiTheme.ink)

            Text("for “\(query)”")
                .font(.subheadline.weight(.regular))
                .foregroundStyle(ChoraiTheme.secondaryInk)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var resultCountLabel: String {
        manager.total == 1 ? "1 result" : "\(manager.total) results"
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            RotatingLoaderView()
            Text("Searching your Library")
                .font(.subheadline.weight(.regular))
                .foregroundStyle(ChoraiTheme.secondaryInk)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 96)
        .accessibilityLabel("Searching your Library")
    }

    private func errorState(_ error: NetworkError) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(ChoraiTheme.secondaryInk)

            Text("Search couldn’t be completed")
                .font(.body.weight(.semibold))
                .foregroundStyle(ChoraiTheme.ink)

            Text(error.localizedDescription)
                .font(.footnote.weight(.regular))
                .foregroundStyle(ChoraiTheme.secondaryInk)
                .multilineTextAlignment(.center)

            Button("Try Again", action: onRetry)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChoraiTheme.ink)
                .frame(minWidth: 120, minHeight: 44)
                .background(
                    Capsule().fill(ChoraiTheme.surface)
                )
                .accessibilityIdentifier("home.search.retry")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 72)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(ChoraiTheme.secondaryInk)

            Text("No Library results")
                .font(.body.weight(.semibold))
                .foregroundStyle(ChoraiTheme.ink)

            Text("Try another title or phrase.")
                .font(.subheadline.weight(.regular))
                .foregroundStyle(ChoraiTheme.secondaryInk)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 96)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func resultCard(_ result: LibrarySearchCard) -> some View {
        switch scope {
        case .notes:
            NotesCard(
                card: result.card,
                onShowMenu: { _ in onShowMenu(result) },
                onCardTap: onCardTap
            )

        case .collect:
            HomePostCard(
                profileImage: result.author?.avatar ?? "",
                name: result.author?.username ?? "Unknown author",
                time: relativeTime(result.sortKey.updatedAt),
                content: result.card.content,
                contentJSON: result.card.contentJSON,
                backgroundMediaRef: result.card.backgroundMediaRef,
                tags: result.card.tags,
                showSpark: true,
                favoriteCount: result.card.favoriteCount ?? 0,
                cardId: result.card.id,
                rate: result.card.rate,
                authorId: result.author?.id,
                menuCardData: result.card,
                onShowMenu: { _ in onShowMenu(result) },
                onCardTap: onCardTap,
                onUnfavorite: onUnfavorite,
                onAvatarTap: onAvatarTap
            )
        }
    }

    private func relativeTime(_ date: Date?) -> String {
        guard let date else {
            return "Recently updated"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
