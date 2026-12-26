import Foundation
import XCTest
@testable import CoreFlow

@MainActor
final class SharedCaptureTests: XCTestCase {
    func testOrdinaryQuoteSourceAndThoughtStaySeparate() throws {
        let link = "https://example.org/essay?chapter=2#intro"
        let item = try SharedCapture(quote: "  Between\npages  ", source: link, thought: "周五提案").validated()
        XCTAssertEqual(item.plainText, "周五提案\nBetween\npages\n" + link)
        let body = try item.noteBody()
        XCTAssertEqual(body.content, item.plainText)
        let blocks = try XCTUnwrap(NoteSyncPayload.documentObject(body)["blocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.compactMap { $0["type"] as? String }, ["paragraph", "quote", "paragraph"])
        let inline = try XCTUnwrap(blocks.last?["content"] as? [[String: Any]])
        XCTAssertEqual(inline.first?["href"] as? String, link)
        XCTAssertEqual(SharedCapture.received(text: link, url: link).quote, "")
        XCTAssertEqual(SharedCapture.received(text: link, url: nil).source, link)
        XCTAssertEqual(SharedCapture.received(text: "words", url: nil).quote, "words")
        XCTAssertThrowsError(try SharedCapture(quote: " ", source: "", thought: "only").validated())
        XCTAssertThrowsError(try SharedCapture(quote: "safe", source: "file:///private/path", thought: "").validated())
        XCTAssertThrowsError(try SharedCapture(quote: String(repeating: "字", count: 10001), source: "", thought: "").validated())
    }

    func testReviewSanitizesSharedAndManuallyEditedSecrets() throws {
        let href = "https://alice:secret@docs.example.com/share?chapter=2&access_token=secret#id_token=secret"
        var item = SharedCapture.received(text: "Quote \(href)", url: href)
        XCTAssertEqual(item.source, "https://docs.example.com/share?chapter=2")
        XCTAssertEqual(item.quote, "Quote " + item.source)
        item.thought = "Check https://example.org/doc?aPi_Key=secret"
        item.source += "&%74oKen=secret"
        let clean = try item.validated()
        XCTAssertFalse(clean.plainText.contains("secret"))
        XCTAssertFalse(clean.plainText.contains("alice"))
        XCTAssertEqual(try clean.validated(), clean)
        XCTAssertThrowsError(try SharedCapture(quote: "", source: "javascript:danger", thought: "").validated())
    }

    func testScopeBoundEvenAfterLogoutAndSignInOrEnvironmentChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = SharedCaptureInbox(directory: directory)
        let share = SharedCaptureInbox(directory: directory)
        let none = try await share.current()
        XCTAssertNil(none)
        try await host.bind(actorID: "a", environment: "local")
        let active = try await share.current()
        let session = try XCTUnwrap(active)
        let item = SharedCapture.received(text: "A only", url: nil)
        try await share.enqueue(item, for: session)
        try await share.enqueue(item, for: session)
        try await host.bind(actorID: "b", environment: "local")
        let other = try await host.pending(actorID: "b", environment: "local")
        XCTAssertTrue(other.isEmpty)
        try await host.bind(actorID: "a", environment: "another")
        let remote = try await host.pending(actorID: "a", environment: "another")
        XCTAssertTrue(remote.isEmpty)
        try await host.unbind()
        try await host.bind(actorID: "a", environment: "local")
        do { try await share.enqueue(item, for: session); XCTFail("stale share") } catch SharedCaptureError.sessionChanged {}
        let items = try await host.pending(actorID: "a", environment: "local")
        XCTAssertEqual(items, [item])
    }
}
