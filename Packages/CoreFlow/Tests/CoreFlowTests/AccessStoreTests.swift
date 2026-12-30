import Foundation
import XCTest
@testable import CoreFlow

@MainActor
final class AccessStoreTests: XCTestCase {
    func testOnlyExplicitPublicModesSkipSignupAccessCode() {
        for mode in ["open", "public_beta"] {
            XCTAssertFalse(AuthAccessPair.isRequiredForSignup(mode: mode))
        }
        for mode: String? in [nil, "", "private_beta", "open ", "unavailable", "other"] {
            XCTAssertTrue(AuthAccessPair.isRequiredForSignup(mode: mode))
        }
    }

    func testCaptureAcceptsOnlyCanonicalJoinURL() {
        let service = AccessServiceStub()
        let codes = CodeMemoryStore()
        let store = AccessStore(service: service, codes: codes, hosts: ["chorai.app"])

        XCTAssertTrue(store.capture(URL(string: "https://chorai.app/join#code=CRAI-AAAA-BBBB")!))
        XCTAssertEqual(codes.load(), "CRAI-AAAA-BBBB")
        XCTAssertFalse(store.capture(URL(string: "https://evil.example/join#code=CRAI-EVIL-CODE")!))
        XCTAssertFalse(store.capture(URL(string: "https://chorai.app/join?code=CRAI-LEAK")!))
        XCTAssertFalse(store.capture(URL(string: "https://chorai.app/join#ref=WAITLIST01")!))
        XCTAssertFalse(store.capture(URL(string: "https://chorai.app/other#code=CRAI-OTHER")!))
        for invalid in [
            "https://chorai.com/join#code=CRAI-OLD1",
            "https://www.chorai.app/join#code=CRAI-NONE",
            "http://chorai.app/join#code=CRAI-1111",
            "https://name@chorai.app/join#code=CRAI-1111",
            "https://chorai.app:8443/join#code=CRAI-1111",
            "https://chorai.app/join/#code=CRAI-1111",
            "https://chorai.app/join?other=x#code=CRAI-1111",
            "https://chorai.app/join#code=CRAI-1111&code=CRAI-2222",
            "https://chorai.app/join#code=CRAI-1111%26other%3Dx",
            "https://chorai.app/join#code=CRAI-%252D1111",
            "https://chorai.app/join#code=CRAI-123",
            "https://chorai.app/join#code=CRAI-🪴001"
        ] {
            XCTAssertFalse(store.capture(URL(string: invalid)!))
            XCTAssertEqual(codes.load(), "CRAI-AAAA-BBBB")
        }
        XCTAssertTrue(store.capture(URL(string: "https://chorai.app/join#code=CRAI%2D1234")!))
        XCTAssertEqual(store.pendingCode, "CRAI-1234")
    }

    func testSuccessfulClaimClearsPendingCodeAndAllowsProduct() async {
        let service = AccessServiceStub()
        service.claimResult = .success(
            ClaimResult(
                access: AccessState(
                    mode: "private_beta",
                    status: "allowed",
                    scope: "product_full",
                    reasonCode: nil
                ),
                cohort: "invited_beta"
            )
        )
        let codes = CodeMemoryStore()
        codes.save("CRAI-AAAA-BBBB")
        let store = AccessStore(service: service, codes: codes, hosts: ["chorai.app"])

        await store.claim()

        XCTAssertEqual(store.phase, .allowed)
        XCTAssertNil(codes.load())
        XCTAssertNil(store.pendingCode)
    }

    func testShortAccessCodeIsClaimedUnchanged() async {
        let service = AccessServiceStub()
        service.claimResult = .success(
            ClaimResult(
                access: AccessState(
                    mode: "private_beta",
                    status: "allowed",
                    scope: "product_full",
                    reasonCode: nil
                ),
                cohort: "invited_beta"
            )
        )
        let codes = CodeMemoryStore()
        codes.save("CRAI-7KQ9")
        let store = AccessStore(service: service, codes: codes, hosts: ["chorai.app"])

        await store.claim()

        XCTAssertEqual(service.claimInputs.map(\.accessCode), ["CRAI-7KQ9"])
    }

    func testMalformedAllowedStateFailsClosed() async {
        let service = AccessServiceStub()
        service.stateResult = .success(
            AccessState(
                mode: "mystery",
                status: "allowed",
                scope: "product_full",
                reasonCode: nil
            )
        )
        let store = AccessStore(
            service: service,
            codes: CodeMemoryStore(),
            hosts: ["chorai.app"]
        )

        await store.load()

        XCTAssertEqual(store.phase, .failed)
    }

    func testVerifiedAdministratorCanEnterAndLaterDenialClosesAccess() async {
        let service = AccessServiceStub()
        service.stateResult = .success(AccessState(mode: "unavailable", status: "allowed", scope: nil, reasonCode: "admin_bypass"))
        let store = AccessStore(service: service, codes: CodeMemoryStore(), hosts: ["chorai.app"])
        await store.load()
        XCTAssertEqual(store.phase, .allowed)
        service.stateResult = .success(AccessState(mode: "private_beta", status: "required", scope: nil, reasonCode: "grant_required"))
        await store.load()
        XCTAssertEqual(store.phase, .required)
    }

    func testRateLimitedClaimKeepsThePendingCodeAndDoesNotAutomaticallyRetry() async {
        let service = AccessServiceStub()
        let codes = CodeMemoryStore()
        codes.save("CRAI-AAAA-BBBB")
        let store = AccessStore(service: service, codes: codes, hosts: ["chorai.app"])
        service.claimResult = .failure(AccessClaimError.rateLimited(retryAfterSeconds: 47))
        await store.claim()
        XCTAssertEqual(store.phase, .required)
        XCTAssertEqual(store.message, "Too many checks. Try again in 47 seconds.")
        XCTAssertEqual(codes.load(), "CRAI-AAAA-BBBB")
        XCTAssertEqual(service.claimInputs.count, 1)
        service.claimResult = .failure(AccessClaimError.rateLimited(retryAfterSeconds: nil))
        await store.claim()
        XCTAssertEqual(store.message, "Too many checks. Try again shortly.")
        XCTAssertEqual(service.claimInputs.first?.idempotencyKey, service.claimInputs.last?.idempotencyKey)
    }

    func testClaimFailureKeepsCodeAndReusesAttemptKey() async {
        let service = AccessServiceStub()
        service.claimResult = .failure(AccessStubError.failed)
        let codes = CodeMemoryStore()
        codes.save("CRAI-AAAA-BBBB")
        let store = AccessStore(service: service, codes: codes, hosts: ["chorai.app"])

        await store.claim()
        await store.claim()

        XCTAssertEqual(store.phase, .required)
        XCTAssertEqual(codes.load(), "CRAI-AAAA-BBBB")
        XCTAssertEqual(service.claimInputs.count, 2)
        XCTAssertEqual(
            service.claimInputs[0].idempotencyKey,
            service.claimInputs[1].idempotencyKey
        )
        XCTAssertEqual(store.message, "We could not use that code. Check it and try again.")
    }

    func testReplacingCodeCreatesNewAttemptKey() async {
        let service = AccessServiceStub()
        service.claimResult = .failure(AccessStubError.failed)
        let codes = CodeMemoryStore()
        let store = AccessStore(service: service, codes: codes, hosts: ["chorai.app"])

        store.save("CRAI-AAAA-BBBB")
        await store.claim()
        store.save("CRAI-CCCC-DDDD")
        await store.claim()

        XCTAssertNotEqual(
            service.claimInputs[0].idempotencyKey,
            service.claimInputs[1].idempotencyKey
        )
    }
}

private enum AccessStubError: Error { case failed }

private final class AccessServiceStub: AccessServing, @unchecked Sendable {
    var stateResult: Result<AccessState, Error> = .success(
        AccessState(
            mode: "private_beta",
            status: "required",
            scope: nil,
            reasonCode: "grant_required"
        )
    )
    var claimResult: Result<ClaimResult, Error> = .failure(AccessStubError.failed)
    private(set) var claimInputs: [ClaimInput] = []

    func get() async throws -> AccessState { try stateResult.get() }

    func claim(_ input: ClaimInput) async throws -> ClaimResult {
        claimInputs.append(input)
        return try claimResult.get()
    }
}

private final class CodeMemoryStore: CodeStoring, @unchecked Sendable {
    private var value: String?

    func load() -> String? { value }
    func save(_ code: String) { value = code }
    func clear() { value = nil }
}
