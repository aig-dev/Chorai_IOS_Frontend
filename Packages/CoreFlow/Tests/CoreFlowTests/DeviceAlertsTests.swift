import Foundation
import XCTest
@testable import CoreFlow

@MainActor
private final class TestAlertSystem: DeviceAlertSystem {
    var permission = false
    var prompts: [Bool] = []
    var registrations = 0
    var stops = 0
    var permissionGate: CheckedContinuation<Bool, Never>?
    var pause = false

    func authorized(prompt: Bool) async throws -> Bool {
        prompts.append(prompt)
        if pause { return await withCheckedContinuation { permissionGate = $0 } }
        return permission
    }
    func register() { registrations += 1 }
    func stop() { stops += 1 }
}

@MainActor
private final class TestAlertClient: DeviceAlertServing {
    var tokens: [String] = []
    var removals: [String] = []
    var shouldFail = false
    var pause = false
    var inFlight: CheckedContinuation<String, Never>?

    func register(deviceToken: String) async throws -> String {
        tokens.append(deviceToken)
        if shouldFail { throw URLError(.notConnectedToInternet) }
        if pause { return await withCheckedContinuation { inFlight = $0 } }
        return "registration-\(tokens.count)"
    }
    func remove(id: String) async throws {
        removals.append(id)
        if shouldFail { throw URLError(.notConnectedToInternet) }
    }
}

@MainActor
final class DeviceAlertsTests: XCTestCase {
    private let system = TestAlertSystem()
    private let server = TestAlertClient()
    private let owner = "local.reader"
    private let suite = "device-alert-tests." + UUID().uuidString
    private lazy var preferences = UserDefaults(suiteName: suite)!
    private lazy var store = DeviceAlerts(system: system, preferences: preferences)

    override func tearDown() async throws {
        preferences.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func testNoPromptOrTransmissionUntilOptInAndPermission() async {
        await store.activate(owner: owner, generation: 1, client: server)
        await store.receive(token: Data([1]))
        XCTAssertTrue(system.prompts.isEmpty)
        XCTAssertEqual(store.phase, .off)
        await store.setEnabled(true)
        XCTAssertEqual(system.prompts, [true])
        XCTAssertEqual(store.phase, .denied)
        await store.receive(token: Data([1]))
        XCTAssertEqual(system.registrations, 0)
        XCTAssertTrue(server.tokens.isEmpty)
    }

    func testRotationFreshSystemRegistrationAndRevocationAfterRestart() async {
        system.permission = true
        await store.activate(owner: owner, generation: 1, client: server)
        await store.setEnabled(true)
        XCTAssertEqual(system.registrations, 1)
        await store.receive(token: Data([0, 10, 255, 30]))
        await store.receive(token: Data([2, 9, 254, 31]))
        XCTAssertEqual(server.tokens, ["000aff1e", "0209fe1f"])
        XCTAssertEqual(store.phase, .on)
        XCTAssertTrue(store.isEnabled(for: owner))
        XCTAssertFalse(store.isEnabled(for: "other"))
        XCTAssertFalse(String(describing: preferences.persistentDomain(forName: suite)).contains("0209fe1f"))

        let resumed = DeviceAlerts(system: system, preferences: preferences)
        await resumed.activate(owner: owner, generation: 2, client: server)
        XCTAssertEqual(system.registrations, 2)
        XCTAssertEqual(system.prompts.filter { $0 }.count, 1)
        XCTAssertEqual(server.tokens.count, 2)
        system.permission = false
        await resumed.activate(owner: owner, generation: 2, client: server)
        XCTAssertEqual(server.removals, ["registration-2"])
        XCTAssertEqual(resumed.phase, .denied)
        XCTAssertFalse(resumed.isEnabled(for: owner))
        XCTAssertGreaterThan(system.stops, 0)
    }

    func testRetriesWithoutReusingTokenOrPromptingAgain() async {
        system.permission = true
        await store.activate(owner: owner, generation: 1, client: server)
        await store.setEnabled(true)
        store.registrationFailed()
        XCTAssertEqual(store.phase, .retry)
        await store.activate(owner: owner, generation: 1, client: server)
        server.shouldFail = true
        await store.receive(token: Data([10]))
        XCTAssertEqual(store.phase, .retry)
        server.shouldFail = false
        await store.activate(owner: owner, generation: 1, client: server)
        await store.receive(token: Data([11]))
        XCTAssertEqual(server.tokens, ["0a", "0b"])
        XCTAssertEqual(system.prompts.filter { $0 }.count, 1)
        server.shouldFail = true
        await store.setEnabled(false)
        XCTAssertEqual(store.phase, .removalPending)
        XCTAssertFalse(store.isEnabled(for: owner))
        server.shouldFail = false
        let resumed = DeviceAlerts(system: system, preferences: preferences)
        await resumed.activate(owner: owner, generation: 2, client: server)
        XCTAssertEqual(server.removals, ["registration-2", "registration-2"])
        XCTAssertEqual(resumed.phase, .off)
        XCTAssertEqual(system.registrations, 3)
    }

    func testSignOutAndAccountSwitchNeverTransferPermissionOrRegistration() async {
        system.permission = true
        await store.activate(owner: owner, generation: 1, client: server)
        await store.setEnabled(true)
        await store.receive(token: Data([11]))
        let next = TestAlertClient()
        await store.activate(owner: "local.other", generation: 2, client: next)
        await store.receive(token: Data([12]))
        XCTAssertTrue(next.tokens.isEmpty)
        XCTAssertEqual(server.removals, ["registration-1"])
        XCTAssertEqual(store.phase, .off)
        await store.setEnabled(true)
        await store.receive(token: Data([13]))
        await store.deactivate()
        await store.receive(token: Data([14]))
        XCTAssertEqual(next.tokens, ["0d"])
        XCTAssertEqual(next.removals, ["registration-1"])
        XCTAssertFalse(store.isEnabled(for: "local.other"))
        XCTAssertEqual(store.phase, .off)
    }

    func testLatePermissionCannotEnableAnotherAccount() async {
        system.pause = true
        await store.activate(owner: owner, generation: 1, client: server)
        let task = Task { await store.setEnabled(true) }
        for _ in 0..<100 where system.permissionGate == nil { await Task.yield() }
        XCTAssertNotNil(system.permissionGate)
        await store.activate(owner: "local.other", generation: 2, client: TestAlertClient())
        system.permissionGate?.resume(returning: true)
        await task.value
        XCTAssertEqual(system.registrations, 0)
        XCTAssertEqual(store.phase, .off)
    }

    func testLateReceiptSurvivesFailedDisconnectUntilRetry() async {
        system.permission = true
        server.pause = true
        await store.activate(owner: owner, generation: 1, client: server)
        await store.setEnabled(true)
        let pending = Task { await store.receive(token: Data([23])) }
        for _ in 0..<100 where server.inFlight == nil { await Task.yield() }
        let off = Task { await store.setEnabled(false) }
        for _ in 0..<100 where store.isEnabled(for: owner) { await Task.yield() }
        server.shouldFail = true
        server.inFlight?.resume(returning: "cleanup")
        await pending.value
        await off.value
        XCTAssertEqual(store.phase, .removalPending)
        XCTAssertFalse(store.isEnabled(for: owner))
        server.shouldFail = false
        await store.activate(owner: owner, generation: 1, client: server)
        XCTAssertEqual(server.removals, ["cleanup", "cleanup"])
        XCTAssertEqual(store.phase, .off)
    }

    func testLateRegistrationIsRemovedOnTheOriginalSession() async {
        system.permission = true
        server.pause = true
        await store.activate(owner: owner, generation: 1, client: server)
        await store.setEnabled(true)
        let pending = Task { await store.receive(token: Data([1])) }
        for _ in 0..<100 where server.inFlight == nil { await Task.yield() }
        XCTAssertNotNil(server.inFlight)
        let off = Task { await store.setEnabled(false) }
        for _ in 0..<100 where store.isEnabled(for: owner) { await Task.yield() }
        server.inFlight?.resume(returning: "late-id")
        await pending.value
        await off.value
        XCTAssertEqual(server.removals, ["late-id"])
        XCTAssertFalse(store.isEnabled(for: owner))
        XCTAssertEqual(store.phase, .off)
    }
}
