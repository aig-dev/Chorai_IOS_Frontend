import XCTest
@testable import CoreFlow

@MainActor
final class VoiceNoteTests: XCTestCase {
    private final class Source: VoiceNoteSource {
        var capability: VoiceNoteReadiness = .ready
        var allowed = true
        var fail = false
        var events: [String] = []
        var receive: (@MainActor (String) -> Void)?
        var trouble: (@MainActor () -> Void)?
        var beforeEnd: (@MainActor () -> Void)?
        func readiness() async -> VoiceNoteReadiness { events.append("check"); return capability }
        func install() async throws { events.append("install"); capability = .ready }
        func microphonePermission() async -> Bool { events.append("permission"); return allowed }
        func start(finalText: @escaping @MainActor (String) -> Void,
                   interrupted: @escaping @MainActor () -> Void) async throws {
            events.append("start")
            receive = finalText
            trouble = interrupted
        }
        func finish() async throws {
            events.append("stop")
            beforeEnd?()
            if fail { throw CancellationError() }
        }
        func cancel() { events.append("cancel") }
    }

    func testNeverRequestsMicrophoneBeforeAvailabilityAndExplicitModelPreparation() async {
        let source = Source()
        let input = VoiceNoteSession(source: source, authorized: { true })
        XCTAssertTrue(source.events.isEmpty)
        source.capability = .unavailable
        await input.start()
        XCTAssertEqual(input.phase, .failed(.unsupported))
        XCTAssertFalse(source.events.contains("permission"))
        source.capability = .needsDownload
        await input.start()
        XCTAssertEqual(input.phase, .needsDownload)
        XCTAssertFalse(source.events.contains("install"))
        XCTAssertFalse(source.events.contains("permission"))
        source.allowed = false
        await input.start(prepareModel: true)
        XCTAssertEqual(input.phase, .failed(.microphone))
        XCTAssertTrue(source.events.contains("install"))
        XCTAssertFalse(source.events.contains("start"))
        XCTAssertNil(input.takeText())
    }

    func testFinalTextArrivesOnceAndLateEventsCannotReplaceAnEdit() async {
        let source = Source()
        let input = VoiceNoteSession(source: source, authorized: { true })
        await input.start()
        await input.start()
        source.receive?("今天去 Zürich。")
        source.beforeEnd = { [weak source] in source?.receive?(" Check Q3.") }
        await input.stop()
        await input.stop()
        XCTAssertEqual(source.events.filter { $0 == "start" }.count, 1)
        XCTAssertEqual(source.events.filter { $0 == "stop" }.count, 1)
        XCTAssertEqual(input.takeText(), "今天去 Zürich。 Check Q3.")
        source.receive?("late")
        XCTAssertNil(input.takeText())
        XCTAssertTrue(input.text.isEmpty)
    }

    func testNoEmptyDraftOnSilenceAndKeepsOnlyFinalSegmentsWhenInterrupted() async {
        let source = Source()
        let input = VoiceNoteSession(source: source, authorized: { true })
        await input.start()
        source.receive?(" ")
        await input.stop()
        XCTAssertEqual(input.phase, .failed(.silence))
        XCTAssertNil(input.takeText())
        await input.start()
        source.receive?("第一页。")
        let old = source.receive
        source.trouble?()
        XCTAssertEqual(input.phase, .failed(.interrupted))
        old?("unconfirmed")
        XCTAssertEqual(input.takeText(), "第一页。")
        XCTAssertNil(input.takeText())
    }

    func testRetryStartsANewTakeAndRejectsTheInterruptedCallback() async {
        let source = Source()
        let input = VoiceNoteSession(source: source, authorized: { true })
        await input.start()
        source.receive?("Interrupted words")
        let stale = source.receive
        source.trouble?()
        await input.start()
        stale?(" should be ignored")
        source.receive?("New")
        source.receive?(" thought")
        await input.stop()
        XCTAssertEqual(input.phase, .ready)
        XCTAssertEqual(input.takeText(), "New thought")
        XCTAssertNil(input.takeText())
    }

    func testSilentRetryNeverAutomaticallySavesTheInterruptedTake() async {
        let source = Source()
        let input = VoiceNoteSession(source: source, authorized: { true })
        await input.start()
        source.receive?("Confirmed fragment")
        input.interrupt()
        await input.start()
        source.receive?(" ")
        await input.stop()
        XCTAssertEqual(input.phase, .failed(.silence))
        // The interrupted fragment is still available via the explicit Use text action.
        XCTAssertEqual(input.takeText(), "Confirmed fragment")
        XCTAssertNil(input.takeText())
    }

    func testRetryKeepsOnlyTheLatestConfirmedFragmentAndCancelClearsIt() async {
        let source = Source()
        let input = VoiceNoteSession(source: source, authorized: { true })
        await input.start()
        source.receive?("First")
        input.interrupt()
        await input.start()
        source.receive?("Second")
        input.interrupt()
        XCTAssertEqual(input.text, "Second")
        await input.start()
        input.cancel()
        source.receive?("late")
        await input.start()
        await input.stop()
        XCTAssertEqual(input.phase, .failed(.silence))
        XCTAssertNil(input.takeText())
    }

    func testCancelDuringFinishingAndAccountChangeDiscardStaleCallbacks() async {
        final class Access { var valid = true }
        let access = Access()
        let source = Source()
        let input = VoiceNoteSession(source: source, authorized: { access.valid })
        await input.start()
        source.receive?("a")
        source.beforeEnd = { [weak input] in input?.cancel() }
        await input.stop()
        source.receive?("b")
        XCTAssertNil(input.takeText())
        XCTAssertTrue(input.text.isEmpty)
        source.beforeEnd = nil
        await input.start()
        source.receive?("c")
        access.valid = false
        source.receive?("d")
        await input.stop()
        XCTAssertNil(input.takeText())
        XCTAssertEqual(input.text, "")
        XCTAssertTrue(source.events.contains("cancel"))
    }

    func testDeadlineStopsAutomaticallyAndFailureOffersConfirmedText() async throws {
        let source = Source()
        let input = VoiceNoteSession(source: source, limit: .milliseconds(10), authorized: { true })
        await input.start()
        source.receive?("One.")
        source.fail = true
        let deadline = ContinuousClock.now + .seconds(2)
        while input.phase == .recording && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(input.phase, .failed(.interrupted))
        XCTAssertEqual(input.takeText(), "One.")
        XCTAssertEqual(source.events.filter { $0 == "stop" }.count, 1)
    }
}
