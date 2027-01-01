import XCTest
import Combine
import CoreFlow
import os
@testable import ArcNote

@MainActor
final class CardDetailReaderTests: XCTestCase {
    func testChatReferenceAndDetailShareReadWhilePublisherCancellationOnlyRetiresItsWaiter() async throws {
        let started = expectation(description: "started")
        let received = expectation(description: "chat received")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let reader = CardDetailReader(session: { 1 }, fetch: { network.getCardDetailPublisher(cardId: $0, presentsError: false) })
        let unusedPublisher = reader.referencedNote(cardID: "card")
        XCTAssertEqual(fixture.count, 0)
        let cancelled = unusedPublisher.sink(receiveCompletion: { _ in }, receiveValue: { _ in XCTFail("Cancelled subscriber received") })
        let chat = reader.referencedNote(cardID: "card").sink(receiveCompletion: { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
        }, receiveValue: { note in XCTAssertEqual(note.id, "card"); received.fulfill() })
        let detail = Task { try await reader.confirmed(cardID: "card") }
        await fulfillment(of: [started], timeout: 3)
        cancelled.cancel()
        fixture.respond(HTTPFixture.detail)
        _ = try await detail.value
        await fulfillment(of: [received], timeout: 3)
        XCTAssertEqual(fixture.count, 1)
        chat.cancel()
    }

    func testSharedReadSurvivesOneCancelledWaiter() async throws {
        let started = expectation(description: "started")
        let stopped = expectation(description: "not stopped"); stopped.isInverted = true
        let fixture = HTTPFixture(onStart: { started.fulfill() }, onStop: { stopped.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let reader = CardDetailReader(session: { 1 }, fetch: { network.getCardDetailPublisher(cardId: $0, presentsError: false) })
        let one = Task { try await reader.confirmed(cardID: "card") }
        let two = Task { try await reader.confirmed(cardID: "card") }
        await fulfillment(of: [started], timeout: 3)
        one.cancel()
        fixture.respond(HTTPFixture.detail)
        let detail = try await two.value
        XCTAssertEqual(detail.id, "card")
        do { _ = try await one.value; XCTFail("Expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(fixture.count, 1)
        XCTAssertNotNil(reader.cached(cardID: "card"))
        await fulfillment(of: [stopped], timeout: 0.05)
    }

    func testSessionInvalidationCancelsHTTPAndNextConfirmationStartsAgain() async throws {
        let started = expectation(description: "first")
        let nextStarted = expectation(description: "next")
        let stopped = expectation(description: "HTTP canceled")
        let sequence = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let count = sequence.withLock { $0 += 1; return $0 }
            if count == 1 { started.fulfill() } else { nextStarted.fulfill() }
        }, onStop: { stopped.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        var generation: UInt64? = 1
        let reader = CardDetailReader(session: { generation }, fetch: { network.getCardDetailPublisher(cardId: $0, presentsError: false) })
        let first = Task { try await reader.confirmed(cardID: "card") }
        await fulfillment(of: [started], timeout: 3)
        generation = 2
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        await fulfillment(of: [stopped], timeout: 3)
        fixture.respond(HTTPFixture.detail)
        do { _ = try await first.value; XCTFail("Old result accepted") } catch {}
        XCTAssertNil(reader.cached(cardID: "card"))
        let next = Task { try await reader.confirmed(cardID: "card") }
        await fulfillment(of: [nextStarted], timeout: 3)
        fixture.respond(HTTPFixture.detail, at: 1)
        let detail = try await next.value
        XCTAssertEqual(detail.id, "card")
        XCTAssertEqual(fixture.count, 2)
    }

    func testDetailGETStartsOnlyOnSubscriptionAndCancelsRealRequest() async {
        let started = expectation(description: "started")
        let stopped = expectation(description: "stopped")
        let fixture = HTTPFixture(onStart: { started.fulfill() }, onStop: { stopped.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let publisher = network.getCardDetailPublisher(cardId: "card", presentsError: false)
        XCTAssertEqual(fixture.count, 0)
        let token = publisher.sink(receiveCompletion: { _ in XCTFail("Canceled request delivered") }, receiveValue: { _ in XCTFail("Canceled request delivered") })
        await fulfillment(of: [started], timeout: 3)
        token.cancel()
        await fulfillment(of: [stopped], timeout: 3)
    }
}

@MainActor
final class CardSupplementaryReadTests: XCTestCase {
    private let links = #"{"success":true,"data":{"incoming_links":[],"outgoing_links":[]}}"#
    private let profile = #"{"success":true,"data":{"actor_id":"author","username":"Writer","follower_count":1,"following_count":2,"is_following":false}}"#

    private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    // Send a real response to every observed HTTP request, including duplicates
    // on an unoptimized build. Count requests only once all three readers return.
    private func assertShared(_ read: () -> AnyPublisher<Bool, NetworkError>,
                              fixture: HTTPFixture, response: String) async throws {
        var tokens = Set<AnyCancellable>()
        var received = 0
        var answered = 0
        for consumers in [3, 1] {
            received = 0
            let previous = answered
            for _ in 0..<consumers {
                read().sink(receiveCompletion: {
                    if case .failure(let error) = $0 { XCTFail("\(error)") }
                }, receiveValue: { valid in
                    XCTAssertTrue(valid)
                    received += 1
                }).store(in: &tokens)
            }
            try await waitUntil {
                while answered < fixture.count {
                    XCTAssertEqual(fixture.request(at: answered).httpMethod, "GET")
                    fixture.respond(response, at: answered)
                    answered += 1
                }
                return received == consumers
            }
            XCTAssertEqual(answered - previous, 1, "HTTP count for \(consumers) concurrent readers")
        }
        withExtendedLifetime(tokens) {}
    }

    func testThreeLinkConsumersShareOneRequestAndReopeningReadsAgain() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        try await assertShared({
            network.getCardLinks(cardId: "card").map(\.success).eraseToAnyPublisher()
        }, fixture: fixture, response: links)
        XCTAssertEqual(fixture.request().url?.query, "include=cards")
    }

    func testThreeFollowConsumersShareOneRequestAndReopeningReadsAgain() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        try await assertShared({
            network.checkFollowStatus(targetActorIds: ["author"])
                .map { $0.data["author"] == false }.eraseToAnyPublisher()
        }, fixture: fixture, response: profile)
    }

    func testOneCancellationDoesNotStopAnotherReaderAndFailureAllowsRetry() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session, errorPresenter: { _ in })
        let first = network.getCardLinks(cardId: "card").sink(receiveCompletion: { _ in XCTFail() },
            receiveValue: { _ in XCTFail() })
        let failure = expectation(description: "remaining reader sees failure")
        let second = network.getCardLinks(cardId: "card").sink(receiveCompletion: {
            if case .failure = $0 { failure.fulfill() }
        }, receiveValue: { _ in XCTFail() })
        try await waitUntil { fixture.count > 0 }
        first.cancel()
        fixture.fail()
        await fulfillment(of: [failure], timeout: 2)
        XCTAssertEqual(fixture.count, 1)
        let next = fixture.count
        let retry = expectation(description: "new request after failure")
        let token = network.getCardLinks(cardId: "card").sink(receiveCompletion: { _ in },
            receiveValue: { _ in retry.fulfill() })
        try await waitUntil { fixture.count > next }
        fixture.respond(links, at: next)
        await fulfillment(of: [retry], timeout: 2)
        withExtendedLifetime((second, token)) {}
    }

    func testSessionRetiresBothHTTPReadsAndNextSessionCanRead() async throws {
        let stops = expectation(description: "both retired HTTP requests stopped")
        stops.expectedFulfillmentCount = 2
        let fixture = HTTPFixture(onStop: { stops.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let oldLinks = network.getCardLinks(cardId: "card").sink(receiveCompletion: { _ in },
            receiveValue: { _ in XCTFail("old card delivered") })
        let oldFollow = network.checkFollowStatus(targetActorIds: ["author"]).sink(receiveCompletion: { _ in },
            receiveValue: { _ in XCTFail("old follow delivered") })
        try await waitUntil { fixture.count == 2 }
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        await fulfillment(of: [stops], timeout: 2)
        let fresh = expectation(description: "new session reads independently")
        let current = network.getCardLinks(cardId: "card").sink(receiveCompletion: { _ in },
            receiveValue: { _ in fresh.fulfill() })
        try await waitUntil { fixture.count == 3 }
        for index in 0..<3 {
            fixture.respond(fixture.request(at: index).url?.path.hasSuffix("/links") == true ? links : profile, at: index)
        }
        await fulfillment(of: [fresh], timeout: 2)
        withExtendedLifetime((oldLinks, oldFollow, current)) {}
    }

    func testCardInvalidationCancelsOnlyMatchingLinks() async throws {
        let stopped = expectation(description: "retired card")
        let fixture = HTTPFixture(onStop: { stopped.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let old = network.getCardLinks(cardId: "old").sink(receiveCompletion: { _ in },
            receiveValue: { _ in XCTFail("revoked card delivered") })
        try await waitUntil { fixture.count == 1 }
        let received = expectation(description: "other card remains readable")
        let other = network.getCardLinks(cardId: "other").sink(receiveCompletion: { _ in },
            receiveValue: { _ in received.fulfill() })
        try await waitUntil { fixture.count == 2 }
        NotificationCenter.default.post(name: .cardReadInvalidated, object: "old")
        await fulfillment(of: [stopped], timeout: 2)
        fixture.respond(links)
        fixture.respond(links, at: 1)
        await fulfillment(of: [received], timeout: 2)
        withExtendedLifetime((old, other)) {}
    }

    func testFollowReceiptRetiresOlderStatusBeforeAnotherRead() async throws {
        let stopped = expectation(description: "old follow GET canceled")
        let fixture = HTTPFixture(onStop: { stopped.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let old = network.checkFollowStatus(targetActorIds: ["author"]).sink(receiveCompletion: { _ in },
            receiveValue: { _ in XCTFail("pre-write status delivered") })
        try await waitUntil { fixture.count == 1 }
        let receipt = expectation(description: "write acknowledged")
        let write = network.followUser(targetActorId: "author").sink(receiveCompletion: { _ in },
            receiveValue: { _ in receipt.fulfill() })
        try await waitUntil { fixture.count == 2 }
        XCTAssertEqual(fixture.request(at: 1).httpMethod, "POST")
        fixture.respond(#"{"success":true,"message":"ok"}"#, at: 1)
        await fulfillment(of: [receipt, stopped], timeout: 2)
        let after = expectation(description: "fresh follow GET")
        let fresh = network.checkFollowStatus(targetActorIds: ["author"]).sink(receiveCompletion: { _ in },
            receiveValue: { value in XCTAssertEqual(value.data["author"], true); after.fulfill() })
        try await waitUntil { fixture.count == 3 }
        fixture.respond(profile)
        fixture.respond(profile.replacingOccurrences(of: "false", with: "true"), at: 2)
        await fulfillment(of: [after], timeout: 2)
        withExtendedLifetime((old, write, fresh)) {}
    }

    func testLinkReceiptRetiresBothSidesAfterJournalConfirmation() async throws {
        prepareLinkAuth()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stopped = expectation(description: "reads for both ends canceled")
        stopped.expectedFulfillmentCount = 2
        let fixture = HTTPFixture(onStop: { stopped.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session,
                                     linkWriteJournal: NoteLinkWriteJournal(directory: root))
        network.setAuthToken("synthetic-link-token")
        let reloaded = expectation(description: "readers get the complete post-write snapshot")
        reloaded.expectedFulfillmentCount = 2
        let readers = ["source", "target"].map { id in
            network.getCardLinks(cardId: id).sink(receiveCompletion: { _ in },
                receiveValue: { value in
                    XCTAssertEqual(value.message, "fresh")
                    reloaded.fulfill()
                })
        }
        try await waitUntil { fixture.count == 2 }
        let write = Task { try await network.createCardLink(cardId: "source", reques: LinkRequest(linkedCardId: "target")) }
        try await waitUntil { fixture.count == 3 }
        let key = try XCTUnwrap(fixture.request(at: 2).value(forHTTPHeaderField: "Idempotency-Key"))
        fixture.respond(#"{"success":true,"data":{"note_link_id":"exact_link","source_asset_id":"source","target_asset_id":"target","created_at":"2026-11-21T00:00:00Z","state":"ACTIVE","client_request_id":"\#(key)","activity_id":"original_activity","action_log_id":"original_log"}}"#, status: 201, at: 2)
        _ = try await write.value
        await fulfillment(of: [stopped], timeout: 2)
        try await waitUntil { fixture.count == 5 }
        for index in [0, 1] { fixture.respond(links, at: index) }
        for index in [3, 4] {
            fixture.respond(#"{"success":true,"message":"fresh","data":{"incoming_links":[],"outgoing_links":[]}}"#, at: index)
        }
        await fulfillment(of: [reloaded], timeout: 2)
        withExtendedLifetime(readers) {}
    }

    func testReentrantSessionChangeRetiresUndeliveredReadersAndOldPublisher() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let publisher = network.checkFollowStatus(targetActorIds: ["author"])
        let done = expectation(description: "each subscription finishes")
        done.expectedFulfillmentCount = 3
        var received = 0
        let tokens = (0..<3).map { _ in
            publisher.sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in
                received += 1
                if received == 1 { NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil) }
            })
        }
        try await waitUntil { fixture.count == 1 }
        fixture.respond(profile)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(received, 1)
        let late = publisher.sink(receiveCompletion: { _ in }, receiveValue: { _ in XCTFail("retired result replayed") })
        XCTAssertFalse(network.isLoading)
        withExtendedLifetime((tokens, late)) {}
    }

    func testAccessDenialWakesAllWaitersPresentsOnceAndCanRetry() async throws {
        let fixture = HTTPFixture()
        var alerts = 0
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session, errorPresenter: { _ in alerts += 1 })
        let failures = expectation(description: "server denial")
        failures.expectedFulfillmentCount = 2
        let readers = (0..<2).map { _ in
            network.getCardLinks(cardId: "card").sink(receiveCompletion: { result in
                guard case .failure(let error) = result else { return XCTFail() }
                XCTAssertEqual(error.cardReadStatus, 403)
                failures.fulfill()
            }, receiveValue: { _ in XCTFail() })
        }
        try await waitUntil { fixture.count == 1 }
        fixture.respond(#"{"message":"Denied","error_code":"FORBIDDEN"}"#, status: 403)
        await fulfillment(of: [failures], timeout: 2)
        XCTAssertEqual(alerts, 1)
        let retry = Task { try await NetworkManager.firstValue(network.getCardLinks(cardId: "card")) }
        try await waitUntil { fixture.count == 2 }
        fixture.respond(links, at: 1)
        let value = try await retry.value
        XCTAssertEqual(value?.success, true)
        withExtendedLifetime(readers) {}
    }

    func testForcedLinkReadCancelsOlderHTTPAndRebindsItsActiveWaiters() async throws {
        let stopped = expectation(description: "force replaced old GET")
        let fixture = HTTPFixture(onStop: { stopped.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let received = expectation(description: "both get fresh links")
        received.expectedFulfillmentCount = 2
        let previous = network.getCardLinks(cardId: "card").sink(receiveCompletion: { _ in },
            receiveValue: { _ in received.fulfill() })
        try await waitUntil { fixture.count == 1 }
        let fresh = network.getCardLinks(cardId: "card", requiringNewRead: true).sink(receiveCompletion: { _ in },
            receiveValue: { _ in received.fulfill() })
        await fulfillment(of: [stopped], timeout: 2)
        try await waitUntil { fixture.count == 2 }
        fixture.respond(links, at: 1)
        await fulfillment(of: [received], timeout: 2)
        XCTAssertEqual(fixture.count, 2)
        withExtendedLifetime((previous, fresh)) {}
    }

    private func finishRead<Value>(_ publisher: AnyPublisher<Value, NetworkError>,
                                   _ fixture: HTTPFixture, at index: Int, body: String) async throws {
        let received = expectation(description: "initial response delivered")
        let token = publisher.sink(receiveCompletion: { _ in }, receiveValue: { _ in received.fulfill() })
        try await waitUntil { fixture.count > index }
        fixture.respond(body, at: index)
        await fulfillment(of: [received], timeout: 2)
        withExtendedLifetime(token) {}
    }

    private func assertReplay<Value>(_ publisher: AnyPublisher<Value, NetworkError>, allowed: Bool,
                                     file: StaticString = #filePath, line: UInt = #line) {
        var delivered = false
        var completed = false
        let token = publisher.sink(receiveCompletion: { _ in completed = true }, receiveValue: { _ in delivered = true })
        XCTAssertTrue(completed, file: file, line: line)
        XCTAssertEqual(delivered, allowed, file: file, line: line)
        withExtendedLifetime(token) {}
    }

    func testReentrantCardInvalidationStopsRemainingDeliveriesAndOnlyRevokesMatchingID() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let other = network.getCardLinks(cardId: "other")
        try await finishRead(other, fixture, at: 0, body: links)
        let first = network.getCardLinks(cardId: "card")
        try await finishRead(first, fixture, at: 1, body: links)
        let current = network.getCardLinks(cardId: "card")
        let done = expectation(description: "remaining waiters complete without the revoked value")
        done.expectedFulfillmentCount = 3
        var values = 0
        let readers = (0..<3).map { _ in
            current.sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in
                values += 1
                if values == 1 { NotificationCenter.default.post(name: .cardReadInvalidated, object: "card") }
            })
        }
        try await waitUntil { fixture.count == 3 }
        fixture.respond(links, at: 2)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(values, 1)
        assertReplay(first, allowed: false)
        assertReplay(current, allowed: false)
        assertReplay(other, allowed: true)
        try await finishRead(network.getCardLinks(cardId: "card"), fixture, at: 3, body: links)
        withExtendedLifetime(readers) {}
    }

    func testConfirmedFollowWriteRevokesRetainedStatusEvenAfterHTTPCompleted() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let old = network.checkFollowStatus(targetActorIds: ["author"])
        try await finishRead(old, fixture, at: 0, body: profile)
        let write = network.followUser(targetActorId: "author")
        try await finishRead(write, fixture, at: 1, body: #"{"success":true,"message":"ok"}"#)
        assertReplay(old, allowed: false)
        XCTAssertEqual(fixture.count, 2)
    }

    func testForcedReadRevokesPreviouslyCompletedLinksOnlyForItsOwnCard() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let old = network.getCardLinks(cardId: "card")
        try await finishRead(old, fixture, at: 0, body: links)
        let other = network.getCardLinks(cardId: "other")
        try await finishRead(other, fixture, at: 1, body: links)
        let fresh = network.getCardLinks(cardId: "card", requiringNewRead: true)
        assertReplay(old, allowed: false)
        assertReplay(other, allowed: true)
        try await finishRead(fresh, fixture, at: 2, body: links)
        assertReplay(old, allowed: false)
        assertReplay(fresh, allowed: true)
    }

    func testConfirmedLinkWriteRevokesRetainedPublishersForBothEndpoints() async throws {
        prepareLinkAuth()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session,
                                     linkWriteJournal: NoteLinkWriteJournal(directory: root))
        network.setAuthToken("synthetic-link-token")
        let source = network.getCardLinks(cardId: "source")
        try await finishRead(source, fixture, at: 0, body: links)
        let target = network.getCardLinks(cardId: "target")
        try await finishRead(target, fixture, at: 1, body: links)
        let write = Task { try await network.createCardLink(cardId: "source", reques: LinkRequest(linkedCardId: "target")) }
        try await waitUntil { fixture.count == 3 }
        let key = try XCTUnwrap(fixture.request(at: 2).value(forHTTPHeaderField: "Idempotency-Key"))
        fixture.respond(#"{"success":true,"data":{"note_link_id":"exact_link","source_asset_id":"source","target_asset_id":"target","created_at":"2026-11-21T00:00:00Z","state":"ACTIVE","client_request_id":"\#(key)","activity_id":"original_activity","action_log_id":"original_log"}}"#, status: 201, at: 2)
        _ = try await write.value
        assertReplay(source, allowed: false)
        assertReplay(target, allowed: false)
        XCTAssertEqual(fixture.count, 3)
    }
}
