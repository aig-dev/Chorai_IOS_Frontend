import XCTest
import Combine
import CoreFlow
@testable import ArcNote

@MainActor
final class HomeCardsLoadingTests: XCTestCase {
    func testSameProfilePageSharesFetchAndAdvancesExactlyOnce() async {
        let feed = ProfileFeedProbe()
        let manager = HomeCardsManager(readSession: { 1 }, fetchPublicCards: { actor, page, perPage in feed.fetch(actor, page, perPage) })
        manager.loadPublicProfileCards(actorId: "alice", refresh: true)
        manager.loadPublicProfileCards(actorId: "alice", refresh: true)
        manager.loadPublicProfileCards(actorId: "alice")
        XCTAssertEqual(feed.pages, [1])
        feed.complete(0, count: 20)
        await flush()
        XCTAssertEqual(manager.cards.count, 20)
        manager.loadMoreCards()
        manager.loadPublicProfileCards(actorId: "alice")
        XCTAssertEqual(feed.pages, [1, 2])
        feed.complete(1, count: 3)
        await flush()
        XCTAssertEqual(manager.cards.count, 23)
        XCTAssertFalse(manager.hasMoreData)
        manager.loadPublicProfileCards(actorId: "alice")
        XCTAssertEqual(feed.pages, [1, 2])
    }

    func testProfileSwitchAndSessionChangeRejectOldPage() async {
        let feed = ProfileFeedProbe()
        let manager = HomeCardsManager(readSession: { feed.session }, fetchPublicCards: { actor, page, perPage in feed.fetch(actor, page, perPage) })
        manager.loadPublicProfileCards(actorId: "alice", refresh: true)
        manager.loadPublicProfileCards(actorId: "bob", refresh: true)
        feed.complete(0, count: 20)
        feed.complete(1, count: 1)
        await flush()
        XCTAssertEqual(manager.cards.map(\.content), ["bob"])
        manager.loadPublicProfileCards(actorId: "bob", refresh: true)
        feed.session = 2
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        feed.complete(2, count: 1)
        await flush()
        XCTAssertTrue(manager.cards.isEmpty)
        manager.loadPublicProfileCards(actorId: "bob", refresh: true)
        XCTAssertEqual(feed.pages, [1, 1, 1, 1])
        feed.complete(3, count: 1)
        await flush()
        XCTAssertEqual(manager.cards.count, 1)
    }

    func testRefreshSupersedesPaginationAndFailureCanRetry() async {
        let feed = ProfileFeedProbe()
        let manager = HomeCardsManager(readSession: { 1 }, fetchPublicCards: { actor, page, perPage in feed.fetch(actor, page, perPage) })
        manager.loadPublicProfileCards(actorId: "alice", refresh: true)
        feed.complete(0, count: 20)
        await flush()
        manager.loadMoreCards()
        manager.loadPublicProfileCards(actorId: "alice", refresh: true)
        XCTAssertEqual(feed.pages, [1, 2, 1])
        feed.complete(1, count: 20)
        feed.subjects[2].send(completion: .failure(.noData))
        await flush()
        XCTAssertTrue(manager.cards.isEmpty)
        XCTAssertFalse(manager.isLoading)
        manager.loadPublicProfileCards(actorId: "alice")
        XCTAssertEqual(feed.pages, [1, 2, 1, 1])
        feed.complete(3, count: 2)
        await flush()
        XCTAssertEqual(manager.cards.count, 2)
    }

    private func flush() async { await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } } }
}

@MainActor
final class CollectionsLoadingTests: XCTestCase {
    func testSaveShowsKnownPreviewImmediatelyAndReconcilesWithTheServer() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let initial = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(1)
        try feed.complete(0, ids: [])
        await initial.value
        let card = FlowCard(id: "added", title: nil, content: "already visible", contentHash: nil, tags: [],
                            isPublic: true, createdAt: "", updatedAt: "", favoriteCount: 2, likeCount: 0,
                            commentCount: 0, rate: 0, isFavorited: true, isLiked: false, isPinned: false, pinnedAt: nil,
                            author: .init(id: "other", username: "Writer", avatarURL: nil), isOwner: false)
        CardEngagementCenter.shared.publishFavorite(.init(cardID: card.id, isFavorited: true, favoriteCount: 2))
        manager.showSavedPreview(card)
        manager.showSavedPreview(card)
        XCTAssertEqual(manager.favorites.map(\.content), ["already visible"])
        await Task.yield()
        XCTAssertEqual(feed.pages, [1], "Complete previews do not need a new list read")
        let refresh = Task { await manager.refreshFavorites() }
        await feed.waitForRead(2)
        try feed.complete(1, ids: ["added"])
        await refresh.value
        XCTAssertEqual(manager.favorites.map(\.content), ["added"])
        XCTAssertEqual(manager.favorites.first?.favoritedAt, "2026-10-01T12:00:00Z")
    }

    func testRemovalBeforeOpeningCollectionsCannotResurrectAPreview() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let card = FlowCard(id: "removed", title: nil, content: "saved", contentHash: nil, tags: [],
                            isPublic: true, createdAt: "", updatedAt: "", favoriteCount: 2, likeCount: 0,
                            commentCount: 0, rate: 0, isFavorited: true, isLiked: false, isPinned: false, pinnedAt: nil,
                            author: .init(id: "other", username: "Writer", avatarURL: nil), isOwner: false)
        manager.showSavedPreview(card)
        XCTAssertEqual(manager.favorites.map(\.id), [card.id])
        CardEngagementCenter.shared.publishFavorite(.init(cardID: card.id, isFavorited: false, favoriteCount: 1))
        XCTAssertTrue(manager.favorites.isEmpty)
        XCTAssertTrue(feed.pages.isEmpty)
        XCTAssertFalse(manager.hasLoaded)
    }

    func testEmptyIsAResultAndRefreshKeepsItUntilSuccess() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let first = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(1)
        XCTAssertFalse(manager.hasLoaded)
        let simultaneous = Task { await manager.loadIfNeeded() }
        await Task.yield()
        XCTAssertEqual(feed.pages, [1])
        try feed.complete(0, ids: [])
        await first.value
        await simultaneous.value
        XCTAssertTrue(manager.hasLoaded)
        feed.now.addTimeInterval(59)
        await manager.loadIfNeeded()
        XCTAssertEqual(feed.pages, [1])
        feed.now.addTimeInterval(1)
        let stale = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(2)
        XCTAssertTrue(manager.hasLoaded)
        XCTAssertTrue(manager.favorites.isEmpty)
        try feed.complete(1, ids: ["fresh"])
        await stale.value
        XCTAssertEqual(manager.favorites.map(\.id), ["fresh"])
        let pull = Task { await manager.refreshFavorites() }
        await feed.waitForRead(3)
        XCTAssertEqual(manager.favorites.map(\.id), ["fresh"])
        feed.fail(2, .timeout)
        await pull.value
        XCTAssertEqual(manager.favorites.map(\.id), ["fresh"])
        XCTAssertTrue(manager.hasLoaded)
    }

    func testUnsuccessfulFirstReadCanRetryAndAccessDenialRetiresSnapshot() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let first = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(1)
        feed.fail(0, .timeout)
        await first.value
        XCTAssertFalse(manager.hasLoaded)
        XCTAssertNotNil(manager.error)
        let retry = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(2)
        try feed.complete(1, ids: ["one"])
        await retry.value
        XCTAssertNil(manager.error)
        let denied = Task { await manager.refreshFavorites() }
        await feed.waitForRead(3)
        feed.fail(2, .forbidden)
        await denied.value
        XCTAssertFalse(manager.hasLoaded)
        XCTAssertTrue(manager.favorites.isEmpty)
    }

    func testFailedBackgroundReadDoesNotRetryOnEveryTabSwitchButPullCanRetry() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let initial = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(1)
        try feed.complete(0, ids: ["saved"])
        await initial.value
        feed.now.addTimeInterval(60)
        feed.offline = true
        await manager.loadIfNeeded()
        for _ in 0..<5 { await manager.loadIfNeeded() }
        XCTAssertEqual(feed.pages, [1, 1])
        XCTAssertEqual(manager.favorites.map(\.id), ["saved"])
        await manager.refreshFavorites()
        XCTAssertEqual(feed.pages, [1, 1, 1])
        feed.now.addTimeInterval(60)
        await manager.loadIfNeeded()
        XCTAssertEqual(feed.pages, [1, 1, 1, 1])
    }

    func testPageFailureRetriesSamePageAndRefreshPreservesScrolledRows() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let first = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(1)
        let ids = (0..<20).map(String.init)
        try feed.complete(0, ids: ids, total: 22)
        await first.value
        let second = Task { await manager.loadMoreFavorites() }
        await feed.waitForRead(2)
        feed.fail(1, .timeout)
        await second.value
        XCTAssertEqual(manager.favorites.map(\.id), ids)
        let retry = Task { await manager.loadMoreFavorites() }
        await feed.waitForRead(3)
        XCTAssertEqual(feed.pages, [1, 2, 2])
        try feed.complete(2, ids: ["20", "21"], total: 22)
        await retry.value
        XCTAssertFalse(manager.hasMoreData)
        let refresh = Task { await manager.refreshFavorites() }
        await feed.waitForRead(4)
        try feed.complete(3, ids: ids, total: 22)
        await feed.waitForRead(5)
        XCTAssertEqual(manager.favorites.map(\.id), ids + ["20", "21"])
        try feed.complete(4, ids: ["20", "new"], total: 22)
        await refresh.value
        XCTAssertEqual(manager.favorites.map(\.id), ids + ["20", "new"])
    }

    func testSessionChangeRetiresEvenALateSuccessfulRead() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let initial = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(1)
        try feed.complete(0, ids: ["old"])
        await initial.value
        let stale = Task { await manager.refreshFavorites() }
        await feed.waitForRead(2)
        feed.session = 2
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        XCTAssertTrue(manager.favorites.isEmpty)
        XCTAssertFalse(manager.hasLoaded)
        let next = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(3)
        try feed.complete(2, ids: ["new"])
        await next.value
        try feed.complete(1, ids: ["old"])
        await stale.value
        XCTAssertEqual(manager.favorites.map(\.id), ["new"])
    }

    func testConfirmedChangesWinAgainstAnOlderRead() async throws {
        let feed = FavoritesProbe()
        let manager = feed.manager()
        let initial = Task { await manager.loadIfNeeded() }
        await feed.waitForRead(1)
        try feed.complete(0, ids: ["gone", "private"])
        await initial.value
        let stale = Task { await manager.refreshFavorites() }
        await feed.waitForRead(2)
        CardEngagementCenter.shared.publishFavorite(.init(cardID: "gone", isFavorited: false, favoriteCount: 0))
        XCTAssertEqual(manager.favorites.map(\.id), ["private"])
        NotificationCenter.default.post(name: .cardReadInvalidated, object: "private")
        XCTAssertTrue(manager.favorites.isEmpty)
        try feed.complete(1, ids: ["gone", "private"])
        await stale.value
        XCTAssertTrue(manager.favorites.isEmpty)
        XCTAssertTrue(manager.hasLoaded)
        CardEngagementCenter.shared.publishFavorite(.init(cardID: "added", isFavorited: true, favoriteCount: 1))
        await feed.waitForRead(3)
        try feed.complete(2, ids: ["added"])
        await manager.loadIfNeeded()
        XCTAssertEqual(manager.favorites.map(\.id), ["added"])
    }
}

@MainActor
private final class FavoritesProbe {
    var now = Date(timeIntervalSince1970: 100)
    var session: UInt64? = 1
    var offline = false
    var pages: [Int] = []
    private var pending: [Int: CheckedContinuation<FavoritesListResponse, Error>] = [:]

    func manager() -> FavoritesManager {
        FavoritesManager(session: { self.session }, now: { self.now }) { page, count in
            XCTAssertEqual(count, 20)
            if self.offline {
                self.pages.append(page)
                throw NetworkError.timeout
            }
            return try await withCheckedThrowingContinuation { next in
                self.pending[self.pages.count] = next
                self.pages.append(page)
            }
        }
    }

    func waitForRead(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let end = ContinuousClock.now + .seconds(2)
        while pages.count < count && ContinuousClock.now < end { await Task.yield() }
        XCTAssertEqual(pages.count, count, file: file, line: line)
    }

    func complete(_ index: Int, ids: [String], total: Int? = nil) throws {
        let continuation = try XCTUnwrap(pending.removeValue(forKey: index))
        let rows = ids.map { id in
            ["favorite_id": "fav-\(id)", "favorited_at": "2026-10-01T12:00:00Z",
             "card": ["id": id, "content": id, "tags": [], "is_public": true, "created_at": "", "updated_at": "",
                      "favorite_count": 1, "like_count": 0, "comment_count": 0, "view_count": 0, "rate": 1,
                      "is_pinned": false, "author": ["actor_id": "author", "username": "Writer"]] as [String: Any]] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: rows)
        continuation.resume(returning: .init(success: true, message: nil,
            data: try JSONDecoder().decode([FavoriteItem].self, from: data),
            meta: .init(total: total ?? ids.count, page: pages[index], perPage: 20)))
    }

    func fail(_ index: Int, _ error: NetworkError) {
        pending.removeValue(forKey: index)?.resume(throwing: error)
    }
}

@MainActor
private final class ProfileFeedProbe {
    var session: UInt64? = 1
    var pages: [Int] = []
    var actors: [String] = []
    var subjects: [PassthroughSubject<UserCardsListResponse, NetworkError>] = []
    func fetch(_ actor: String, _ page: Int, _ perPage: Int) -> AnyPublisher<UserCardsListResponse, NetworkError> {
        XCTAssertEqual(perPage, 20)
        pages.append(page); actors.append(actor)
        let subject = PassthroughSubject<UserCardsListResponse, NetworkError>()
        subjects.append(subject)
        return subject.eraseToAnyPublisher()
    }
    func complete(_ index: Int, count: Int) {
        let cards = (0..<count).map { item in
            UserCard(id: "\(actors[index])-\(pages[index])-\(item)", title: nil, content: actors[index], contentHash: "hash",
                     isPublic: true, tags: [], createdAt: "", updatedAt: "", likeCount: 0, commentCount: nil, isLiked: false,
                     isPinned: false, pinnedAt: nil, isFavorited: nil, favoriteCount: nil, rate: 0)
        }
        subjects[index].send(.init(success: true, message: nil, data: cards, meta: nil))
        subjects[index].send(completion: .finished)
    }
}
