import Foundation
import Combine
import CoreFlow

// MARK: 收藏作者模型
struct FavoriteAuthor: Codable {
    let id: String
    let username: String
    let avatar: String?

    init(id: String, username: String, avatar: String?) {
        self.id = id
        self.username = username
        self.avatar = avatar
    }
}

// MARK: 收藏项目模型
struct FavoriteItem: Codable {
    let id: String
    let title: String?
    let content: String
    let contentJSON: String?
    let contentHash: String?
    let backgroundMediaRef: String?
    let createdAt: String
    let favoritedAt: String
    let isPinned: Bool
    let pinnedAt: String?
    let favoriteCount: Int?
    let tags: [String]?
    let rate: Int
    let author: FavoriteAuthor

    // Display only, until the collection read returns the server timestamp and ordering.
    init(preview card: UserCard, author: FavoriteAuthor, count: Int, savedAt: Date) {
        id = card.id
        title = card.title
        content = card.content
        contentJSON = card.contentJSON
        contentHash = card.contentHash
        backgroundMediaRef = card.backgroundMediaRef
        createdAt = card.createdAt
        favoritedAt = savedAt.ISO8601Format()
        isPinned = card.isPinned
        pinnedAt = card.pinnedAt
        favoriteCount = count
        tags = card.tags
        rate = card.rate
        self.author = author
    }

    enum CodingKeys: String, CodingKey {
        case favoriteId = "favorite_id"
        case card
        case favoritedAt = "favorited_at"
        case id
        case title
        case content
        case contentJSON = "content_json"
        case contentHash = "content_hash"
        case backgroundMediaRef = "background_media_ref"
        case createdAt = "created_at"
        case isPinned = "is_pinned"
        case pinnedAt = "pinned_at"
        case favoriteCount = "favorite_count"
        case tags
        case author
        case rate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        _ = try container.decode(String.self, forKey: .favoriteId)
        let card = try container.decode(Card.self, forKey: .card)
        guard let cardAuthor = card.author else {
            throw DecodingError.keyNotFound(
                CodingKeys.author,
                DecodingError.Context(codingPath: container.codingPath + [CodingKeys.card], debugDescription: "Go CardDTO author is required for favorites")
            )
        }
        guard let cardIsPinned = card.isPinned else {
            throw DecodingError.keyNotFound(
                CodingKeys.isPinned,
                DecodingError.Context(codingPath: container.codingPath + [CodingKeys.card], debugDescription: "Go CardDTO is_pinned is required for favorites")
            )
        }

        id = card.id
        title = card.title
        content = card.content
        contentJSON = card.contentJSON
        contentHash = card.contentHash
        backgroundMediaRef = card.backgroundMediaRef
        createdAt = card.createdAt
        favoritedAt = try container.decode(String.self, forKey: .favoritedAt)
        isPinned = cardIsPinned
        pinnedAt = card.pinnedAt
        favoriteCount = card.favoriteCount
        tags = card.tags
        rate = card.rate
        author = FavoriteAuthor(id: cardAuthor.id, username: cardAuthor.username, avatar: cardAuthor.avatar)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encode(content, forKey: .content)
        try container.encodeIfPresent(contentJSON, forKey: .contentJSON)
        try container.encodeIfPresent(contentHash, forKey: .contentHash)
        try container.encodeIfPresent(backgroundMediaRef, forKey: .backgroundMediaRef)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(favoritedAt, forKey: .favoritedAt)
        try container.encode(isPinned, forKey: .isPinned)
        try container.encodeIfPresent(pinnedAt, forKey: .pinnedAt)
        try container.encodeIfPresent(favoriteCount, forKey: .favoriteCount)
        try container.encodeIfPresent(tags, forKey: .tags)
        try container.encode(rate, forKey: .rate)
        try container.encode(author, forKey: .author)
    }
}

// MARK: 分页信息模型
struct PaginationInfo: Codable {
    let page: Int
    let perPage: Int
    let total: Int
    let pages: Int
    
    enum CodingKeys: String, CodingKey {
        case page
        case perPage = "per_page"
        case total
        case pages
    }
}

// MARK: 收藏列表响应模型
struct FavoritesListResponse: Codable {
    let success: Bool
    let message: String?
    let data: [FavoriteItem]
    let meta: PaginationMeta?
    
    var pagination: PaginationInfo {
        let resolved = meta ?? PaginationMeta(total: data.count, page: 1, perPage: data.count)
        return PaginationInfo(page: resolved.page, perPage: resolved.perPage, total: resolved.total, pages: resolved.totalPages)
    }
}

// MARK: 收藏管理器
@MainActor
final class FavoritesManager: ObservableObject {
    static let shared = FavoritesManager()

    @Published private(set) var favorites: [FavoriteItem] = []
    @Published private(set) var hasMoreData = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var error: NetworkError?

    // A successful empty page is as reusable as a populated page.
    private var currentPage = 0
    var hasLoaded: Bool { currentPage > 0 }
    private var lastRefresh: Date?
    private var owner: UInt64?
    private var read: Task<Void, Never>?
    private let session: @MainActor () -> UInt64?
    private let now: @MainActor () -> Date
    private let fetch: @MainActor (Int, Int) async throws -> FavoritesListResponse
    private let perPage = 20

    init(session: @escaping @MainActor () -> UInt64? = { AuthManager.shared.cardReadSession },
         now: @escaping @MainActor () -> Date = Date.init,
         fetch: @escaping @MainActor (Int, Int) async throws -> FavoritesListResponse = {
             try await NetworkManager.shared.getFavorites(page: $0, perPage: $1)
         }) {
        self.session = session
        self.now = now
        self.fetch = fetch
        let center = NotificationCenter.default
        center.publisher(for: .cardReadSessionDidChange).sink { [weak self] _ in
            self?.reset()
        }.store(in: &cancellables)
        center.publisher(for: .cardReadInvalidated).sink { [weak self] event in
            if let id = event.object as? String { self?.remove(cardID: id) }
        }.store(in: &cancellables)
        CardEngagementCenter.shared.favorites.sink { [weak self] change in
            guard let self else { return }
            if change.isFavorited {
                guard hasLoaded || read != nil else { return }
                // Invalidate older results immediately. The same commit callback can
                // supply the card and author before we need to fetch a missing row.
                cancelRead()
                Task { @MainActor [weak self, owner] in
                    guard let self, let owner, self.owner == owner, session() == owner,
                          !hasLoaded || !favorites.contains(where: { $0.id == change.cardID }) else { return }
                    lastRefresh = nil
                    startRead(page: 1)
                }
            } else {
                remove(cardID: change.cardID)
            }
        }.store(in: &cancellables)
    }

    // Called only after a successful save. A source may already have a complete preview
    // even when the user hasn't opened Collections this session.
    func showSavedPreview(_ card: FlowCard, count: Int? = nil) {
        guard let author = card.author else { return }
        showSavedPreview(card.asUserCard, author: .init(id: author.id, username: author.username, avatar: author.avatarURL),
                         count: count ?? card.favoriteCount)
    }

    func showSavedPreview(_ card: UserCard, author: FavoriteAuthor, count: Int) {
        guard card.isPublic, card.isOwner != true, let active = session() else { return }
        if owner != active { reset(); owner = active }
        guard !favorites.contains(where: { $0.id == card.id }) else { return }
        favorites.insert(FavoriteItem(preview: card, author: author, count: count, savedAt: now()), at: 0)
        if !hasLoaded && favorites.count > perPage { favorites.removeLast() }
    }

    func loadIfNeeded() async {
        if owner != session() { reset() }
        if let read { await read.value; return }
        if let lastRefresh, (0..<60).contains(now().timeIntervalSince(lastRefresh)) { return }
        await startRead(page: 1)?.value
    }

    func refreshFavorites() async {
        if isLoadingMore { cancelRead() }
        await startRead(page: 1)?.value
    }

    func loadMoreFavorites() async {
        guard hasMoreData, read == nil else { return }
        guard owner == session(), lastRefresh != nil else { await loadIfNeeded(); return }
        await startRead(page: currentPage + 1)?.value
    }

    @discardableResult
    private func startRead(page: Int) -> Task<Void, Never>? {
        guard let active = session() else { reset(); error = .unauthorized; return nil }
        if owner != active { reset(); owner = active }
        if let read { return read }
        error = nil
        isLoadingMore = page > 1
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    read = nil
                    isLoadingMore = false
                }
            }
            do {
                // Replace the loaded window atomically. Returning to page 1 alone
                // would drop rows under a reader scrolled into a later page.
                let loadedPages = max(currentPage, (favorites.count + perPage - 1) / perPage)
                var rows = page == 1 ? [] : favorites
                var seen = Set(rows.map(\.id))
                var next = page
                var more = false
                repeat {
                    guard session() == active else { reset(); return }
                    let response = try await fetch(next, perPage)
                    guard !Task.isCancelled else { return }
                    guard session() == active else { reset(); return }
                    let meta = response.pagination
                    guard response.success, meta.page == next, meta.total >= response.data.count,
                          meta.perPage >= response.data.count else { throw NetworkError.decodingError }
                    let previousCount = rows.count
                    rows.append(contentsOf: response.data.filter { seen.insert($0.id).inserted })
                    more = next < meta.pages && rows.count > previousCount
                    next += 1
                } while more && next <= loadedPages
                currentPage = next - 1
                if page == 1 { lastRefresh = now() }
                hasMoreData = more
                favorites = rows
            } catch {
                guard !Task.isCancelled else { return }
                guard session() == active else { reset(); return }
                let failure = error as? NetworkError ?? .networkError(error)
                if failure.invalidatesCardRead {
                    reset()
                } else if page == 1, lastRefresh != nil {
                    // Keep a usable snapshot through a transient outage. Tapping
                    // between tabs should not retry on every visit. Pull still can.
                    lastRefresh = now()
                }
                self.error = failure
            }
        }
        read = task
        return task
    }

    private func remove(cardID: String) {
        guard read != nil || favorites.contains(where: { $0.id == cardID }) else { return }
        let needsRead = hasLoaded ? hasMoreData || lastRefresh == nil : read != nil
        cancelRead()
        favorites.removeAll { $0.id == cardID }
        // Deleting an item shifts subsequent page offsets.
        if needsRead {
            lastRefresh = nil
            startRead(page: 1)
        }
    }

    private func cancelRead() {
        read?.cancel()
        read = nil
        isLoadingMore = false
    }

    private func reset() {
        cancelRead()
        owner = nil
        currentPage = 0
        lastRefresh = nil
        favorites = []
        hasMoreData = false
        error = nil
    }

    func unfavoriteCard(cardId: String) {
        guard let active = session() else { return }
        let receipt = NetworkManager.shared.unfavoriteCard(cardId: cardId)
        Task { [weak self] in
            guard let response = try? await NetworkManager.firstValue(receipt),
                  response.success, self?.session() == active else { return }
            CardEngagementCenter.shared.publishFavorite(.init(cardID: cardId, isFavorited: false, favoriteCount: nil))
        }
    }
    
    private var cancellables = Set<AnyCancellable>()
}
