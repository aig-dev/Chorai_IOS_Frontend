import XCTest
import AuthenticationServices
import Combine
import Alamofire
import CoreFlow
import os
@testable import ArcNote

@MainActor
final class NetworkResponseExecutionTests: XCTestCase {
    func testSignupAndCodeRequestsKeepActionableErrorMetadata() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        for (index, status) in [409, 429, 429, 429].enumerated() {
            let operation = Task {
                if index == 3 {
                    _ = try await NetworkManager.firstValue(network.claimAccess(
                        ClaimInput(accessCode: "CRAI-TEST", idempotencyKey: "ios-example")
                    ))
                } else if index == 2 {
                    _ = try await NetworkManager.firstValue(network.sendVerificationCode(email: "reader@example.invalid"))
                } else {
                    _ = try await NetworkManager.firstValue(network.register(
                        username: "Reader", email: "reader@example.invalid", password: "SamplePass42",
                        verificationCode: "123456"
                    ))
                }
            }
            _ = try await waitForDeletionRequest(fixture, at: index)
            if status == 409 {
                fixture.respond(#"{"success":false,"error_code":"CONFLICT","field":"username"}"#,
                                status: status, at: index)
            } else {
                fixture.respond("", status: status, at: index, retryAfter: "47")
            }
            do {
                try await operation.value
                XCTFail("Unexpected signup success")
            } catch NetworkError.api(let actual, _, _, let details) {
                XCTAssertEqual(actual, status)
                XCTAssertEqual(details.field, status == 409 ? .username : nil)
                XCTAssertEqual(details.retryAfterSeconds, status == 429 ? 47 : nil)
            }
        }
    }

    func testDeviceAlertRegistrationSendsOnlyCurrentSessionAndOpaqueReceipt() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        XCTAssertNil(network.deviceAlertClient())
        network.setAuthToken("synthetic-original")
        let original = try XCTUnwrap(network.deviceAlertClient())
        let sending = Task { try await original.register(deviceToken: "002ffe") }
        let post = try await waitForDeletionRequest(fixture, at: 0)
        XCTAssertEqual(post.httpMethod, "POST")
        XCTAssertEqual(post.url?.path, "/api/agent/devices/register")
        XCTAssertNil(post.url?.query)
        XCTAssertEqual(post.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-original")
        XCTAssertFalse(post.httpShouldHandleCookies)
        let body = try JSONSerialization.jsonObject(with: requestBody(post)) as? [String: String]
        XCTAssertEqual(body, ["platform":"IOS", "device_token":"002ffe"])
        let id = "dtk_" + UUID().uuidString.lowercased()
        fixture.respond("{\"token_id\":\"\(id)\"}", status: 201)
        let receipt = try await sending.value
        XCTAssertEqual(receipt, id)

        network.setAuthToken("synthetic-other")
        do {
            _ = try await original.register(deviceToken: "002fff")
            XCTFail("Stale client reused the replacement login")
        } catch {}
        XCTAssertEqual(fixture.count, 1)
        let remove = Task { try await original.remove(id: receipt) }
        let request = try await waitForDeletionRequest(fixture, at: 1)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.path, "/api/agent/devices/" + id)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-original")
        XCTAssertNil(request.url?.query)
        fixture.respond("{}", status: 404, at: 1)
        try await remove.value
    }

    func testDeviceAlertFailureAndMalformedReceiptCannotChangeRequestPath() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic")
        let client = try XCTUnwrap(network.deviceAlertClient())
        for (index, status) in [401, 201, 500].enumerated() {
            let sending = Task { try await client.register(deviceToken: "ff00") }
            _ = try await waitForDeletionRequest(fixture, at: index)
            fixture.respond(#"{"token_id":"../register"}"#, status: status, at: index)
            do {
                _ = try await sending.value
                XCTFail("Invalid response accepted")
            } catch {}
        }
        do {
            try await client.remove(id: "../register")
            XCTFail("Invalid receipt used in path")
        } catch {}
        XCTAssertEqual(fixture.count, 3)
    }

    private func waitForDeletionRequest(_ fixture: HTTPFixture, at index: Int) async throws -> URLRequest {
        for _ in 0..<200 {
            if fixture.count > index { return fixture.request(at: index) }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    private func signInForDeletion(_ id: String, appleUserID: String? = nil) {
        AuthManager.shared.saveUserSession(AuthResponse(success: true, message: nil, data: AuthResponseData(
            token: "token-" + id,
            user: User(id: id, username: "Reader", email: "", avatar: nil, bio: nil, credit: 0,
                       createdAt: "2026-01-01T00:00:00Z"),
            isNewUser: false,
            productAccess: AccessState(mode: "private_beta", status: "allowed", scope: "product_full", reasonCode: nil))), appleUserID: appleUserID)
    }

    func testAppleLoginTransmitsCodeOnlyInANonCachingRequestBody() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("unrelated")
        let request = AppleLoginRequest(identityToken: "identity", authorizationCode: "fresh-apple-code",
                                        userInfo: AppleUserInfo(name: AppleName(firstName: "", lastName: "")),
                                        appleUserID: "local-user")
        let operation = Task { try await NetworkManager.firstValue(network.appleLogin(loginRequest: request)) }
        let wire = try await waitForDeletionRequest(fixture, at: 0)
        XCTAssertNil(wire.url?.query)
        XCTAssertEqual(wire.url?.path, "/api/auth/apple-login")
        XCTAssertEqual(wire.httpMethod, "POST")
        XCTAssertFalse(wire.httpShouldHandleCookies)
        XCTAssertNil(wire.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(wire.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: requestBody(wire)),
                       ["identity_token": "identity", "authorization_code": "fresh-apple-code"])
        fixture.respond(#"{"success":false,"error_code":"INVALID_CREDENTIALS"}"#, status: 401)
        do {
            _ = try await operation.value
            XCTFail("Rejected login returned an authenticated response")
        } catch {}
    }

    func testAppleDeletionOnlyUsesANewGrantOnExplicitConfirmation() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let auth = AuthManager.shared
        signInForDeletion("act_test")
        defer { auth.invalidateLocalSession() }
        let flow = AccountDeletionFlow(intent: .request, network: network)
        for (position, code) in ["discarded", "current-grant"].enumerated() {
            let check = Task { await flow.verify(.apple("identity", authorizationCode: code)) }
            let request = try await waitForDeletionRequest(fixture, at: position)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: requestBody(request)), ["identity_token": "identity"])
            fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"act_test","proof":"test-proof"}}"#, at: position)
            await check.value
            XCTAssertEqual(flow.step, .review)
            if position == 0 { flow.reset() }
        }
        let apply = Task { await flow.confirm() }
        let wire = try await waitForDeletionRequest(fixture, at: 2)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(wire)) as? [String: Any])
        XCTAssertEqual(json["apple_authorization_code"] as? String, "current-grant")
        XCTAssertEqual(json.count, 3)
        XCTAssertNil(wire.url?.query)
        fixture.fail(at: 2)
        let recovery = try await waitForDeletionRequest(fixture, at: 3)
        XCTAssertEqual(recovery.httpMethod, "GET")
        XCTAssertNil(recovery.httpBody)
        XCTAssertNil(recovery.url?.query)
        fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"act_test"}}"#, at: 3)
        await apply.value
        XCTAssertFalse(String(describing: UserDefaults.standard.dictionaryRepresentation()).contains("current-grant"))
    }

    func testAppleRevocationSurvivesRestartAndCannotClearANewLogin() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let auth = AuthManager.shared
        defer { auth.invalidateLocalSession() }
        signInForDeletion("first", appleUserID: "provider-subject")
        auth.loadUserSession()
        XCTAssertEqual(SessionTokenStore.load(), "token-first")
        await auth.checkAppleCredential(network: network) { user in
            XCTAssertEqual(user, "provider-subject")
            return .authorized
        }
        await auth.checkAppleCredential(network: network) { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertTrue(auth.isAuthenticated)
        await auth.checkAppleCredential(network: network) { _ in
            self.signInForDeletion("second")
            return .revoked
        }
        await auth.checkAppleCredential(network: network) { _ in
            XCTFail("A non-Apple login queried the previous authorization")
            return .revoked
        }
        XCTAssertEqual(auth.currentUser?.id, "second")
        XCTAssertEqual(fixture.count, 0)
        signInForDeletion("first", appleUserID: "provider-subject")
        network.setAuthToken("token-first")
        let checking = Task {
            await auth.checkAppleCredential(network: network) { _ in .revoked }
        }
        let logout = try await waitForDeletionRequest(fixture, at: 0)
        XCTAssertEqual(logout.url?.path, "/api/auth/logout")
        XCTAssertEqual(logout.value(forHTTPHeaderField: "Authorization"), "Bearer token-first")
        XCTAssertFalse(auth.isLoggedIn)
        XCTAssertFalse(auth.canOpenLocalNotes)
        XCTAssertNil(SessionTokenStore.load())
        signInForDeletion("third")
        fixture.respond(#"{"success":true}"#)
        await checking.value
        XCTAssertEqual(auth.currentUser?.id, "third")
    }

    private func aiStatus(revision: Int = 0, enabled: Bool = false, pending: Bool = false, stale: Bool = false) -> String {
        let digest = String(repeating: "a", count: 64)
        let acceptedDigest = stale ? String(repeating: "b", count: 64) : digest
        return #"""
        {"success":true,"data":{"notice":{"available":true,"title":"AI processing","summary":"A controlled notice","digest":"\#(digest)","data_categories":["Notes"],"receivers":[{"id":"local","name":"Test model","policy_url":"https://policy.example.org/"}]},"state":{"decision_id":"test","revision":\#(revision),"enabled":\#(enabled),"notice_digest":"\#(acceptedDigest)"},"effective":\#(enabled && !pending),"needs_reconsent":false,"pending":\#(pending)}}
        """#
    }

    func testAIConsentRequiresFreshMatchingDecisionAndNeverResendsOnRefresh() async throws {
        signInForDeletion("act_ai")
        defer { AuthManager.shared.invalidateLocalSession() }
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic")
        let flow = AIConsentFlow(network: network)
        var sent = 0
        for (index, response) in [aiStatus(revision: 1, enabled: true, pending: true),
                                  aiStatus(revision: 2, enabled: true, stale: true),
                                  aiStatus(revision: 3, enabled: true)].enumerated() {
            let check = Task { await flow.request { if $0 { sent += 1 } } }
            let wire = try await waitForDeletionRequest(fixture, at: index)
            XCTAssertEqual(wire.url?.path, "/api/v1/ai-consent")
            fixture.respond(response, at: index)
            await check.value
            XCTAssertEqual(sent, index == 2 ? 1 : 0)
            flow.cancel()
        }
        let check = Task { await flow.request { if $0 { sent += 1 } } }
        _ = try await waitForDeletionRequest(fixture, at: 3)
        signInForDeletion("act_other")
        fixture.respond(aiStatus(revision: 3, enabled: true), at: 3)
        await check.value
        XCTAssertEqual(sent, 1)
    }

    func testMissingNoticeBlocksNewGrantButAllowsWithdrawal() async throws {
        signInForDeletion("act_missing_notice")
        defer { AuthManager.shared.invalidateLocalSession() }
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic")
        let flow = AIConsentFlow(network: network)
        var sent = false
        let check = Task { await flow.request { sent = $0 } }
        _ = try await waitForDeletionRequest(fixture, at: 0)
        fixture.respond(#"{"success":true,"data":{"notice":{"available":false},"state":{"revision":1,"enabled":true},"effective":true,"pending":false,"needs_reconsent":true}}"#)
        await check.value
        XCTAssertEqual(flow.choice?.allowsProcessing, false)
        await flow.choose(true)
        XCTAssertEqual(fixture.count, 1)
        let withdraw = Task { await flow.choose(false) }
        let request = try await waitForDeletionRequest(fixture, at: 1)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(request)) as? NSDictionary)
        XCTAssertEqual(fields["expected_revision"] as? Int, 1)
        XCTAssertEqual(fields["enabled"] as? Bool, false)
        XCTAssertEqual(fields["notice_digest"] as? String, "")
        let state = #"{"decision_id":"off","revision":2,"enabled":false}"#
        fixture.respond(#"{"success":true,"data":{"decision":\#(state),"current":\#(state),"replayed":false}}"#, at: 1)
        _ = try await waitForDeletionRequest(fixture, at: 2)
        fixture.respond(aiStatus(revision: 2), at: 2)
        await withdraw.value
        XCTAssertEqual(flow.choice?.state.enabled, false)
        XCTAssertFalse(sent)
    }

    func testChangedRevisionBetweenReviewAndContinueDoesNotRunTheAction() async throws {
        signInForDeletion("act_changed")
        defer { AuthManager.shared.invalidateLocalSession() }
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic")
        let flow = AIConsentFlow(network: network)
        var sent = false
        let check = Task { await flow.request { sent = $0 } }
        _ = try await waitForDeletionRequest(fixture, at: 0)
        fixture.respond(aiStatus(revision: 1, enabled: true, pending: true))
        await check.value
        let refresh = Task { await flow.refresh() }
        _ = try await waitForDeletionRequest(fixture, at: 1)
        fixture.respond(aiStatus(revision: 1, enabled: true), at: 1)
        await refresh.value
        XCTAssertEqual(flow.choice?.allowsProcessing, true)
        XCTAssertFalse(sent)
        let submit = Task { await flow.continueAction() }
        _ = try await waitForDeletionRequest(fixture, at: 2)
        fixture.respond(aiStatus(revision: 3, enabled: true), at: 2)
        await submit.value
        XCTAssertFalse(sent)
        XCTAssertTrue(flow.showing)
        XCTAssertNotNil(flow.error)
        flow.cancel()
    }

    func testAIConsentLostChangeReplaysOriginalIdentityThenWaitsForCurrentState() async throws {
        signInForDeletion("act_ai_replay")
        defer { AuthManager.shared.invalidateLocalSession() }
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic")
        let flow = AIConsentFlow(network: network)
        var sent = 0
        let check = Task { await flow.request { if $0 { sent += 1 } } }
        _ = try await waitForDeletionRequest(fixture, at: 0)
        fixture.respond(aiStatus())
        await check.value
        XCTAssertTrue(flow.showing)
        let enable = Task { await flow.choose(true) }
        let wire = try await waitForDeletionRequest(fixture, at: 1)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(wire)) as? NSDictionary)
        XCTAssertEqual(wire.httpMethod, "PUT")
        XCTAssertNotNil(UUID(uuidString: fields["change_id"] as? String ?? ""))
        XCTAssertEqual(fields["expected_revision"] as? Int, 0)
        XCTAssertEqual(fields["notice_digest"] as? String, String(repeating: "a", count: 64))
        fixture.fail(at: 1)
        await enable.value
        XCTAssertNotNil(flow.pendingChange)
        XCTAssertEqual(sent, 0)
        flow.cancel()
        let reopened = AIConsentFlow(network: network)
        XCTAssertEqual(reopened.pendingChange, flow.pendingChange)
        let replay = Task { await reopened.retry() }
        let next = try await waitForDeletionRequest(fixture, at: 2)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: requestBody(next)) as? NSDictionary, fields)
        let state = #"{"decision_id":"test","revision":1,"enabled":true,"notice_digest":"\#(String(repeating: "a", count: 64))"}"#
        fixture.respond(#"{"success":true,"data":{"decision":\#(state),"current":\#(state),"replayed":true}}"#, at: 2)
        _ = try await waitForDeletionRequest(fixture, at: 3)
        fixture.respond(aiStatus(revision: 1, enabled: true, pending: true), at: 3)
        await replay.value
        XCTAssertNil(reopened.pendingChange)
        XCTAssertEqual(reopened.choice?.pending, true)
        XCTAssertEqual(sent, 0)
        let refresh = Task { await reopened.refresh() }
        _ = try await waitForDeletionRequest(fixture, at: 4)
        fixture.respond(aiStatus(revision: 3, enabled: true), at: 4)
        await refresh.value
        XCTAssertEqual(reopened.choice?.allowsProcessing, true)
        XCTAssertEqual(sent, 0)
    }

    func testDeletionLostReceiptReadsStatusThenRetiresOnlyThisAccount() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let auth = AuthManager.shared
        signInForDeletion("act_test")
        defer { auth.invalidateLocalSession() }
        let priorScope = auth.currentNoteScope
        UserProfileManager.shared.creditBalance = CreditBalanceData(balance: 10, updatedAt: "test")
        let flow = AccountDeletionFlow(intent: .request, network: network)
        let verify = Task { await flow.verify(.phone("15500001111", "test")) }
        _ = try await waitForDeletionRequest(fixture, at: 0)
        fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"act_test","proof":"application-only"}}"#)
        await verify.value
        XCTAssertTrue(auth.isAuthenticated)
        XCTAssertEqual(flow.step, .review)
        XCTAssertEqual(fixture.count, 1, "Verification must wait for a separate decision")
        let apply = Task { await flow.confirm() }
        let wire = try await waitForDeletionRequest(fixture, at: 1)
        XCTAssertEqual(wire.httpMethod, "POST")
        XCTAssertEqual(wire.url?.path, "/api/auth/account-deletion")
        XCTAssertEqual(wire.value(forHTTPHeaderField: "Authorization"), "Bearer token-act_test")
        XCTAssertEqual(wire.value(forHTTPHeaderField: "X-Account-Proof"), "application-only")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(wire)) as? [String: Any])
        let key = try XCTUnwrap(json["request_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: key))
        XCTAssertEqual(json["confirm"] as? Bool, true)
        XCTAssertEqual(json.count, 2)
        fixture.fail(at: 1)
        let status = try await waitForDeletionRequest(fixture, at: 2)
        XCTAssertEqual(status.httpMethod, "GET")
        XCTAssertEqual(status.url?.path, "/api/auth/account-deletion")
        XCTAssertNil(status.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(status.value(forHTTPHeaderField: "X-Account-Proof"), "application-only")
        fixture.respond(#"{"success":true,"data":{"state":"pending","account_id":"act_test","request_id":"\#(key)","requested_at":"2026-12-01T22:15:33.778812Z","recover_until":"2026-12-31T22:15:33.778812Z"}}"#, at: 2)
        await apply.value
        XCTAssertEqual(auth.deletionNotice, .pending("2026-12-31T22:15:33.778812Z"))
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertFalse(auth.canOpenLocalNotes)
        XCTAssertFalse(auth.offlineNoteAccess.allows(priorScope))
        XCTAssertNil(auth.currentUser)
        XCTAssertNil(SessionTokenStore.load())
        XCTAssertNil(UserProfileManager.shared.creditBalance)
        await flow.confirm()
        XCTAssertEqual(fixture.count, 3, "The original proof cannot restore an account")
        auth.loadUserSession()
        XCTAssertFalse(auth.isLoggedIn)
        XCTAssertFalse(auth.canOpenLocalNotes)
    }

    func testDeletionRecoveryRequiresFreshPendingIdentityExplicitConsentAndLogin() async throws {
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        let id = UUID().uuidString.lowercased()
        let deadline = "2026-12-01T09:00:00Z"
        let pending = #""state":"pending","account_id":"act_test","request_id":"\#(id)","requested_at":"2026-11-01T09:00:00Z","recover_until":"\#(deadline)""#
        for expired in [false, true] {
            let fixture = HTTPFixture()
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            network.setAuthToken("must-not-leak")
            let flow = AccountDeletionFlow(intent: .status, network: network)
            let verification = Task { await flow.verify(.apple("new-test-token", authorizationCode: "not-for-recovery")) }
            _ = try await waitForDeletionRequest(fixture, at: 0)
            fixture.respond(#"{"success":true,"data":{\#(pending),"proof":"fresh-recovery"}}"#)
            await verification.value
            XCTAssertEqual(flow.step, .pending(deadline))
            XCTAssertEqual(fixture.count, 1)
            XCTAssertFalse(auth.isAuthenticated)
            let restoration = Task { await flow.confirm() }
            let request = try await waitForDeletionRequest(fixture, at: 1)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/auth/account-deletion/restore")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Account-Proof"), "fresh-recovery")
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(request)) as? [String: Any])
            XCTAssertEqual(json["request_id"] as? String, id)
            XCTAssertEqual(json["confirm"] as? Bool, true)
            XCTAssertNil(json["apple_authorization_code"])
            if expired {
                fixture.respond(#"{"success":false,"error_code":"ACCOUNT_DELETION_EXPIRED"}"#, status: 410, at: 1)
            } else {
                fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"act_test","request_id":"\#(id)","restored_at":"2026-11-30T09:00:00Z"}}"#, at: 1)
            }
            await restoration.value
            XCTAssertEqual(flow.step, expired ? .expired(deadline) : .restored)
            await flow.confirm()
            XCTAssertEqual(fixture.count, 2, "No automatic re-login, restore or retry")
            XCTAssertFalse(auth.isLoggedIn)
            XCTAssertNil(SessionTokenStore.load())
        }
    }

    func testDeletionClearsOnlyMatchingSessionCookieAfterPendingStatus() async throws {
        let auth = AuthManager.shared
        signInForDeletion("act_cookie")
        defer { auth.invalidateLocalSession() }
        let url = try XCTUnwrap(URL(string: APIConfiguration.baseURL + "/api/auth"))
        let cookies = HTTPCookieStorage.shared
        let session = try XCTUnwrap(HTTPCookie(properties: [
            .domain: try XCTUnwrap(url.host), .name: "chorai_session", .path: "/", .value: "token-act_cookie"
        ]))
        cookies.setCookie(session)
        defer { cookies.deleteCookie(session) }
        XCTAssertTrue(cookies.cookies(for: url)?.contains(session) == true)
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let flow = AccountDeletionFlow(intent: .status, network: network)
        let operation = Task { await flow.verify(.google("synthetic")) }
        _ = try await waitForDeletionRequest(fixture, at: 0)
        fixture.respond(#"{"success":true,"data":{"proof":"temporary","state":"pending","account_id":"act_cookie","request_id":"\#(UUID().uuidString)","recover_until":"2026-12-01T09:00:00Z"}}"#)
        await operation.value
        XCTAssertFalse(auth.isAuthenticated)
        XCTAssertFalse(cookies.cookies(for: url)?.contains(session) == true)
    }

    func testDeletionRejectsOtherOwnerAndRetiredAccountBeforeAndAfterDispatch() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let auth = AuthManager.shared
        defer { auth.invalidateLocalSession() }
        signInForDeletion("act_A")
        let flow = AccountDeletionFlow(intent: .request, network: network)
        for (index, actor) in ["act_B", "act_A"].enumerated() {
            let verify = Task { await flow.verify(.google("fake")) }
            _ = try await waitForDeletionRequest(fixture, at: index)
            fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"\#(actor)","proof":"temporary"}}"#, at: index)
            await verify.value
            if actor == "act_B" {
                await flow.confirm()
                XCTAssertEqual(flow.step, .verify)
                XCTAssertNotNil(flow.error)
                XCTAssertEqual(fixture.count, 1)
            }
        }
        let submit = Task { await flow.confirm() }
        let wire = try await waitForDeletionRequest(fixture, at: 2)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(wire)) as? [String: Any])
        let id = try XCTUnwrap(json["request_id"] as? String)
        signInForDeletion("act_B")
        fixture.respond(#"{"success":true,"data":{"state":"pending","account_id":"act_A","request_id":"\#(id)","recover_until":"2026-12-31T09:00:00Z"}}"#, at: 2)
        await submit.value
        await flow.confirm()
        XCTAssertEqual(auth.currentUser?.id, "act_B")
        XCTAssertTrue(auth.canEnterProduct)
        XCTAssertNil(auth.deletionNotice)
        XCTAssertEqual(fixture.count, 3)
    }

    func testDeletionDenialAndUnknownOutcomeKeepOriginalRequestAcrossRelaunch() async throws {
        let auth = AuthManager.shared
        defer { auth.invalidateLocalSession() }
        let actorID = "act_retry_" + UUID().uuidString
        signInForDeletion(actorID)
        var first: String?
        for outcome in ["denied", "lost", "accepted"] {
            let fixture = HTTPFixture()
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            let flow = AccountDeletionFlow(intent: .request, network: network)
            let verify = Task { await flow.verify(.email("reader@example.invalid", "test")) }
            _ = try await waitForDeletionRequest(fixture, at: 0)
            fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"\#(actorID)","proof":"temporary"}}"#)
            await verify.value
            let submit = Task { await flow.confirm() }
            let wire = try await waitForDeletionRequest(fixture, at: 1)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(wire)) as? [String: Any])
            let id = try XCTUnwrap(json["request_id"] as? String)
            if let first { XCTAssertEqual(first, id) } else { first = id }
            if outcome == "accepted" {
                fixture.respond(#"{"success":true,"data":{"state":"pending","account_id":"\#(actorID)","request_id":"\#(id)","recover_until":"2026-12-31T09:00:00Z"}}"#, at: 1)
                await submit.value
                XCTAssertEqual(auth.deletionNotice, .pending("2026-12-31T09:00:00Z"))
                continue
            }
            if outcome == "denied" {
                fixture.respond(#"{"success":false,"error_code":"FORBIDDEN"}"#, status: 403, at: 1)
            } else { fixture.fail(at: 1) }
            let check = try await waitForDeletionRequest(fixture, at: 2)
            XCTAssertEqual(check.httpMethod, "GET")
            if outcome == "denied" {
                fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"\#(actorID)"}}"#, at: 2)
            } else { fixture.fail(at: 2) }
            await submit.value
            auth.loadUserSession()
            XCTAssertEqual(auth.isAuthenticated, outcome == "denied")
            XCTAssertEqual(auth.canOpenLocalNotes, outcome == "denied")
            if outcome == "lost" { signInForDeletion(actorID) }
        }
    }

    func testDeletionVerificationNeverSendsSession() async throws {
        let credentials: [(DeletionCredential, [String: String])] = [
            (.email("tester@example.invalid", "test"), ["email": "tester@example.invalid", "password": "test"]),
            (.phone("15500001111", "test"), ["credential_type": "phone", "phone": "15500001111", "password": "test"]),
            (.google("fake-google"), ["id_token": "fake-google"]),
            (.apple("fake-apple"), ["identity_token": "fake-apple"])
        ]
        for (credential, expected) in credentials {
            let started = expectation(description: "fresh verification")
            let fixture = HTTPFixture(onStart: { started.fulfill() })
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            network.setAuthToken("unrelated")
            let operation = Task { try await network.accountDeletion(.verify(credential)) }
            await fulfillment(of: [started], timeout: 4)
            guard fixture.count == 1 else { return XCTFail("Expected verification only") }
            let request = fixture.request()
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/auth/account-deletion/verify")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Account-Proof"))
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: requestBody(request)), expected)
            fixture.respond(#"{"success":true,"data":{"state":"active","account_id":"act_test","proof":"fake-proof"}}"#)
            let result = try await operation.value
            XCTAssertEqual(result.accountID, "act_test")
            XCTAssertEqual(result.state, .active)
            XCTAssertEqual(result.proof, "fake-proof")
            XCTAssertEqual(fixture.count, 1)
        }
    }

    func testMergeJobNetworkAdapterPreservesRecoveryCodes() async throws {
        for (status, code) in [("PLANNED", "TEXT_RESULT_UNCONFIRMED"), ("GENERATING", "IMAGE_RESULT_UNCONFIRMED"), ("FAILED", "MEDIA_UNDERSTANDING_UNAVAILABLE"), ("FAILED", "AI_PROCESSING_DENIED")] {
            let started = expectation(description: "Merge state read")
            let fixture = HTTPFixture(onStart: { started.fulfill() })
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            network.setAuthToken("synthetic-merge-token")
            let service = NetworkCoreMergeService(network: network)
            let request = Task { try await service.job(id: "original-job") }
            await fulfillment(of: [started], timeout: 4)
            let payload: [String: Any] = ["schemaVersion": "merge_job.v1", "jobId": "original-job", "status": status,
                "route": "text_fusion", "surpriseKind": "none", "artifactId": "", "errorCode": code, "pendingMedia": "src_02/unit_004"]
            let bytes = try JSONSerialization.data(withJSONObject: payload)
            fixture.respond(String(decoding: bytes, as: UTF8.self))
            let job = try await request.value
            XCTAssertEqual(job.jobID, "original-job")
            XCTAssertEqual(job.errorCode, code)
            XCTAssertEqual(job.pendingMedia, code == "MEDIA_UNDERSTANDING_UNAVAILABLE" ? "src_02/unit_004" : nil)
            XCTAssertEqual(job.status.serverValue, status)
            XCTAssertEqual(fixture.count, 1)
            XCTAssertEqual(fixture.request(at: 0).httpMethod, "GET")
            XCTAssertEqual(fixture.request(at: 0).url?.path, "/api/merge/jobs/original-job")
        }
    }

    func testChatRetryPreservesWireIdentityAndDecodesReceipt() async throws {
        let starts = (0..<2).map { expectation(description: "Chat send \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-chat-token")
        let request = SendMessageRequest(content: "Retained draft", attachedCardId: "note")
        let failed = expectation(description: "Unconfirmed first send")
        let first = network.sendMessage(conversationId: "chat", request: request)
            .sink(receiveCompletion: { completion in
                if case .failure = completion { failed.fulfill() }
                else { XCTFail("Lost transport must not become success") }
            }, receiveValue: { _ in XCTFail("No receipt was delivered") })
        defer { first.cancel() }
        await fulfillment(of: [starts[0]], timeout: 4)
        guard fixture.count == 1 else { return XCTFail("Missing first send") }
        fixture.fail()
        await fulfillment(of: [failed], timeout: 4)
        XCTAssertEqual(fixture.count, 1, "Transport failure does not automatically create a new send")
        let accepted = expectation(description: "Original send receipt")
        let second = network.sendMessage(conversationId: "chat", request: request)
            .sink(receiveCompletion: { completion in
                if case .failure(let error) = completion { XCTFail("Receipt failed: \(error)") }
            }, receiveValue: { reply in
                XCTAssertEqual(reply.message.id, "accepted")
                XCTAssertEqual(reply.message.conversationID, "chat")
                XCTAssertEqual(reply.message.senderId, "human")
                XCTAssertEqual(reply.message.idempotencyKey, request.idempotencyKey.uuidString.lowercased())
                XCTAssertEqual(reply.message.sourceType, "HUMAN")
                XCTAssertEqual(reply.message.referencedAssetId, "note")
                accepted.fulfill()
            })
        defer { second.cancel() }
        await fulfillment(of: [starts[1]], timeout: 4)
        guard fixture.count == 2 else { return XCTFail("Missing explicit retry") }
        for index in 0..<2 {
            let wire = fixture.request(at: index)
            XCTAssertEqual(wire.httpMethod, "POST")
            XCTAssertEqual(wire.url?.path, "/api/chats/conversations/chat/messages")
            XCTAssertEqual(wire.value(forHTTPHeaderField: "Idempotency-Key"), request.idempotencyKey.uuidString.lowercased())
            let data = try requestBody(wire)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            XCTAssertEqual(body, ["content": "Retained draft", "message_type": "text", "referenced_asset_id": "note"])
        }
        let message: [String: Any] = ["message_id": "accepted", "conversation_id": "chat",
            "sender_actor_id": "human", "receiver_actor_id": "agent", "content": request.content,
            "created_at": "2026-11-28T00:00:00Z", "message_type": "TEXT", "source_type": "HUMAN",
            "idempotency_key": request.idempotencyKey.uuidString.lowercased(), "referenced_asset_id": "note"]
        let receipt = try JSONSerialization.data(withJSONObject: ["success": true, "data": ["message": message]])
        fixture.respond(String(decoding: receipt, as: UTF8.self), at: 1)
        await fulfillment(of: [accepted], timeout: 4)
    }

    func testStoppedSparkPostReleasesKeyButRelaunchWaitsForExplicitRetry() async throws {
        let starts = (0..<3).map { expectation(description: "Spark request \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-spark-token")
        let suite = "spark-stopped-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let persistence = UserDefaultsSparkSessionStore(defaults: defaults)
        let key = UUID()
        try persistence.save(.init(actorID: "synthetic-actor", rootSourceAssetID: "card", nodes: [],
            activeActivityID: nil, pendingTrigger: .init(requestKey: key, sourceAssetID: "card",
                sourcePreview: "Source", parentActivityID: nil, startedAt: Date(), priorActivityID: nil,
                priorVisibleIndex: 0), didShowUpwardCue: false))
        let first = SparkSessionStore(actorID: "synthetic-actor", rootSourceAssetID: "card",
            service: NetworkCoreSparkService(network: network), persistence: persistence)
        let failed = expectation(description: "Stopped Spark")
        let observer = first.$phase.filter { if case .failed = $0 { return true }; return false }
            .prefix(1).sink { _ in failed.fulfill() }
        defer { observer.cancel() }
        first.start()
        await fulfillment(of: [starts[0]], timeout: 4)
        guard fixture.count == 1 else { return XCTFail("Expected original POST") }
        XCTAssertEqual(fixture.request().httpMethod, "POST")
        XCTAssertEqual(fixture.request().value(forHTTPHeaderField: "Idempotency-Key"), key.uuidString.lowercased())
        fixture.respond(#"{"success":false,"error":{"code":"SPARK_PROCESSING_STOPPED","message":"Stopped"}}"#, status: 403)
        await fulfillment(of: [failed], timeout: 4)
        XCTAssertEqual(first.phase, .failed("Spark stopped. Retry to start a new Spark."))
        let saved = try XCTUnwrap(persistence.snapshot(actorID: "synthetic-actor", rootSourceAssetID: "card"))
        XCTAssertNil(saved.pendingTrigger)

        let restarted = SparkSessionStore(actorID: "synthetic-actor", rootSourceAssetID: "card",
            service: NetworkCoreSparkService(network: network), persistence: UserDefaultsSparkSessionStore(defaults: defaults))
        restarted.start()
        guard case .failed = restarted.phase else { return XCTFail("Relaunch must wait for the user's next action") }
        XCTAssertEqual(fixture.count, 1)
        restarted.retryTrigger()
        await fulfillment(of: [starts[1]], timeout: 4)
        guard fixture.count == 2 else { return XCTFail("Missing source refresh") }
        XCTAssertEqual(fixture.request(at: 1).httpMethod, "GET")
        fixture.respond(HTTPFixture.detail, at: 1)
        await fulfillment(of: [starts[2]], timeout: 4)
        guard fixture.count == 3 else { return XCTFail("Missing new explicit Spark") }
        let fresh = fixture.request(at: 2)
        XCTAssertEqual(fresh.httpMethod, "POST")
        XCTAssertEqual(fresh.url, fixture.request().url)
        let freshKey = try XCTUnwrap(fresh.value(forHTTPHeaderField: "Idempotency-Key").flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(freshKey, key)
        XCTAssertEqual(try persistence.snapshot(actorID: "synthetic-actor", rootSourceAssetID: "card")?.pendingTrigger?.requestKey, freshKey)
        fixture.respond(#"{"success":false,"error":{"code":"FORBIDDEN"}}"#, status: 403, at: 2)
    }

    func testStoppedSparkCodeDoesNotReleaseAGetOrDifferentHttpStatus() async {
        for (isRead, status, code) in [(true, 403, "SPARK_PROCESSING_STOPPED"), (false, 503, "SPARK_PROCESSING_STOPPED"),
                                       (false, 403, "FORBIDDEN"), (false, 403, "spark_processing_stopped")] {
            let started = expectation(description: "Spark request")
            let fixture = HTTPFixture(onStart: { started.fulfill() })
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            network.setAuthToken("synthetic-spark-token")
            let service = NetworkCoreSparkService(network: network)
            let response = isRead ? service.activityResults(activityID: "original")
                : service.trigger(sourceAssetID: "card", parentActivityID: nil, requestKey: UUID())
            let rejected = expectation(description: "Recoverable Spark rejection")
            let request = response.sink(receiveCompletion: { completion in
                defer { rejected.fulfill() }
                guard case .failure(let error) = completion else { return XCTFail("Expected a rejection") }
                XCTAssertEqual(error, status == 403 ? .forbidden : .retrievalUnavailable)
            }, receiveValue: { _ in XCTFail("Unexpected Spark receipt") })
            defer { request.cancel() }
            await fulfillment(of: [started], timeout: 4)
            fixture.respond(#"{"success":false,"error":{"code":"\#(code)"}}"#, status: status)
            await fulfillment(of: [rejected], timeout: 4)
        }
    }

    func testCommittedSparkReplyUnavailableRetriesExactActivity() async throws {
        try await assertCommittedSparkRetry(status: 409, reason: "spark_committed_reply_unavailable", code: "CONFLICT")
    }

    func testCommittedSparkSettlementPendingRetriesExactActivity() async throws {
        try await assertCommittedSparkRetry(status: 503, reason: "spark_committed_settlement_pending", code: "SERVICE_UNAVAILABLE")
    }

    private func assertCommittedSparkRetry(status: Int, reason: String, code: String) async throws {
        let starts = (0..<3).map { expectation(description: "Spark outcome request \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-spark-token")
        let suite = "spark-outcome-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SparkSessionStore(actorID: "synthetic-actor", rootSourceAssetID: "card",
            service: NetworkCoreSparkService(network: network),
            persistence: UserDefaultsSparkSessionStore(defaults: defaults))
        let failed = expectation(description: "Committed response unavailable")
        let phase = store.$phase.filter { if case .failed = $0 { return true }; return false }
            .prefix(1).sink { _ in failed.fulfill() }
        defer { phase.cancel() }
        store.start()
        await fulfillment(of: [starts[0]], timeout: 4)
        guard fixture.count == 1 else { return XCTFail("Missing source read") }
        fixture.respond(HTTPFixture.detail)
        await fulfillment(of: [starts[1]], timeout: 4)
        guard fixture.count == 2 else { return XCTFail("Missing Spark execution") }
        XCTAssertEqual(fixture.request(at: 1).httpMethod, "POST")
        let body: [String: Any] = ["success": false, "error": ["code": code, "message": reason,
            "context": ["reason": reason, "activity_id": "act_original"]]]
        fixture.respond(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self), status: status, at: 1)
        await fulfillment(of: [failed], timeout: 4)
        store.retryTrigger()
        await fulfillment(of: [starts[2]], timeout: 4)
        guard fixture.count == 3 else { return XCTFail("Missing outcome recovery") }
        XCTAssertEqual(fixture.request(at: 2).httpMethod, "GET")
        XCTAssertEqual(fixture.request(at: 2).url?.path, "/api/v1/spark/activities/act_original/results")
        XCTAssertEqual((0..<fixture.count).filter { fixture.request(at: $0).httpMethod == "POST" }.count, 1)
        fixture.respond(#"{"success":false,"error":{"code":"SERVICE_UNAVAILABLE","message":"Still unavailable"}}"#, status: 503, at: 2)
    }

    func testUnknownSparkOutcomesPreserveChildWireIdentityAcrossRestart() async throws {
        for outcome in ["lost", "malformed", "spark_commit_unknown", "spark_reservation_unknown", "spark_refund_pending"] {
            let starts = (0..<2).map { expectation(description: "unknown Spark \(outcome) request \($0)") }
            let next = OSAllocatedUnfairLock(initialState: 0)
            let fixture = HTTPFixture(onStart: {
                let index = next.withLock { value in defer { value += 1 }; return value }
                if index < starts.count { starts[index].fulfill() }
            })
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            network.setAuthToken("synthetic-spark-token")
            let suite = "spark-unknown-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let persistence = UserDefaultsSparkSessionStore(defaults: defaults)
            let key = UUID()
            try persistence.save(.init(actorID: "synthetic-actor", rootSourceAssetID: "root",
                nodes: [.init(sourceAssetID: "root", sourcePreview: "Root", activityID: "act_parent", parentActivityID: nil,
                    rootActivityID: "act_parent", chainDepth: 0, visibleIndex: 0)], activeActivityID: "act_parent",
                pendingTrigger: .init(requestKey: key, sourceAssetID: "card", sourcePreview: "Child", parentActivityID: "act_parent",
                    startedAt: Date(), priorActivityID: "act_parent", priorVisibleIndex: 0), didShowUpwardCue: false))
            let first = SparkSessionStore(actorID: "synthetic-actor", rootSourceAssetID: "root",
                service: NetworkCoreSparkService(network: network), persistence: persistence)
            let failed = expectation(description: "unknown result retained")
            let observer = first.$phase.filter { if case .failed = $0 { return true }; return false }.prefix(1).sink { _ in failed.fulfill() }
            defer { observer.cancel() }
            first.start()
            await fulfillment(of: [starts[0]], timeout: 4)
            guard fixture.count == 1 else { return XCTFail("Expected original POST") }
            if outcome == "lost" { fixture.fail() }
            else if outcome == "malformed" { fixture.respond("{", status: 201) }
            else {
                let body: [String: Any] = ["success": false, "error": ["code": "SERVICE_UNAVAILABLE", "message": outcome,
                    "context": ["reason": outcome, "activity_id": "act_original"]]]
                fixture.respond(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self), status: 503)
            }
            await fulfillment(of: [failed], timeout: 4)
            let retained = try XCTUnwrap(persistence.snapshot(actorID: "synthetic-actor", rootSourceAssetID: "root")?.pendingTrigger)
            XCTAssertEqual(retained.requestKey, key)
            XCTAssertNil(retained.committedActivityID)
            let restarted = SparkSessionStore(actorID: "synthetic-actor", rootSourceAssetID: "root",
                service: NetworkCoreSparkService(network: network), persistence: persistence)
            restarted.start()
            await fulfillment(of: [starts[1]], timeout: 4)
            guard fixture.count == 2 else { return XCTFail("Expected original operation retry") }
            let original = fixture.request(), retry = fixture.request(at: 1)
            XCTAssertEqual(original.httpMethod, "POST"); XCTAssertEqual(retry.httpMethod, "POST")
            XCTAssertEqual(retry.url, original.url)
            XCTAssertEqual(original.value(forHTTPHeaderField: "Idempotency-Key"), key.uuidString.lowercased())
            XCTAssertEqual(retry.value(forHTTPHeaderField: "Idempotency-Key"), original.value(forHTTPHeaderField: "Idempotency-Key"))
            let originalBytes = try requestBody(original)
            XCTAssertEqual(try requestBody(retry), originalBytes)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: originalBytes) as? [String: String])
            XCTAssertEqual(body, ["parent_activity_id": "act_parent"])
            fixture.respond(#"{"success":false,"error":{"code":"SERVICE_UNAVAILABLE","message":"Unavailable"}}"#, status: 503, at: 1)
        }
    }

    private func requestBody(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    func testRetiredSparkServiceRejectsLateReceiptAndCannotPostAsReplacementAccount() async throws {
        let started = expectation(description: "original Spark POST")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-first-token")
        let service = NetworkCoreSparkService(network: network)
        let rejected = expectation(description: "retired late receipt rejected")
        let request = service.trigger(sourceAssetID: "card", parentActivityID: nil, requestKey: UUID())
            .sink(receiveCompletion: { completion in
                guard case .failure(.unauthorized) = completion else { XCTFail("Expected retired session rejection"); rejected.fulfill(); return }
                rejected.fulfill()
            }, receiveValue: { _ in XCTFail("Retired Spark receipt was adopted") })
        defer { request.cancel() }
        await fulfillment(of: [started], timeout: 4)
        network.setAuthToken("synthetic-replacement-token")
        fixture.respond(#"{"success":true,"data":{"activity_id":"act_original","root_activity_id":"act_original","chain_depth":0,"groups":{"related":{"name":"related","items":[]},"angles":{"name":"angles","items":[]},"keywords":{"name":"keywords","items":[]}}}}"#, status: 201)
        await fulfillment(of: [rejected], timeout: 4)
        let retryRejected = expectation(description: "old service dispatch rejected")
        let retry = service.trigger(sourceAssetID: "card", parentActivityID: nil, requestKey: UUID())
            .sink(receiveCompletion: { completion in
                guard case .failure(.unauthorized) = completion else { XCTFail("Old service must not dispatch"); retryRejected.fulfill(); return }
                retryRejected.fulfill()
            }, receiveValue: { _ in XCTFail("Unexpected value") })
        defer { retry.cancel() }
        await fulfillment(of: [retryRejected], timeout: 4)
        XCTAssertEqual(fixture.count, 1)
    }

    func testAcknowledgedSparkHydrationFailureRetriesOriginalActivityWithoutPosting() async throws {
        try await assertAcknowledgedSparkHydrationFailure(status: 503)
    }

    func testAcknowledgedSparkHydrationUnauthorizedRetainsOriginalActivity() async throws {
        try await assertAcknowledgedSparkHydrationFailure(status: 401)
    }

    private func assertAcknowledgedSparkHydrationFailure(status: Int) async throws {
        let starts = (0..<4).map { expectation(description: "Spark request \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-spark-token")
        let suite = "spark-recovery-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SparkSessionStore(
            actorID: "synthetic-actor", rootSourceAssetID: "card",
            service: NetworkCoreSparkService(network: network),
            persistence: UserDefaultsSparkSessionStore(defaults: defaults)
        )
        let failed = expectation(description: "Acknowledged result read failed")
        let phase = store.$phase.filter { if case .failed = $0 { return true }; return false }
            .prefix(1).sink { _ in failed.fulfill() }
        defer { phase.cancel() }

        store.start()
        await fulfillment(of: [starts[0]], timeout: 4)
        guard fixture.count == 1 else { return XCTFail("Missing source read") }
        XCTAssertEqual(fixture.request().url?.path, "/api/cards/card")
        fixture.respond(HTTPFixture.detail)
        await fulfillment(of: [starts[1]], timeout: 4)
        guard fixture.count == 2 else { return XCTFail("Missing Spark execution") }
        XCTAssertEqual(fixture.request(at: 1).url?.path, "/api/v1/assets/card/spark")
        XCTAssertEqual(fixture.request(at: 1).httpMethod, "POST")
        fixture.respond(#"{"success":true,"data":{"activity_id":"act_original","root_activity_id":"act_original","chain_depth":0,"groups":{"related":{"name":"related","items":[{"asset_id":"result","version_id":"ver_result","score":1,"origin":"semantic","bucket":"related"}]},"angles":{"name":"angles","items":[]},"keywords":{"name":"keywords","items":[]}}}}"#, status: 201, at: 1)
        await fulfillment(of: [starts[2]], timeout: 4)
        guard fixture.count == 3 else { return XCTFail("Missing result hydration") }
        XCTAssertEqual(fixture.request(at: 2).url?.path, "/api/cards/result")
        fixture.respond(#"{"success":false,"error":{"code":"SERVICE_UNAVAILABLE","message":"Result read unavailable"}}"#, status: status, at: 2)
        await fulfillment(of: [failed], timeout: 4)

        store.retryTrigger()
        await fulfillment(of: [starts[3]], timeout: 4)
        guard fixture.count == 4 else { return XCTFail("Missing recovery read") }
        XCTAssertEqual(fixture.request(at: 3).httpMethod, "GET")
        XCTAssertEqual(fixture.request(at: 3).url?.path, "/api/v1/spark/activities/act_original/results")
        XCTAssertEqual((0..<fixture.count).filter { fixture.request(at: $0).httpMethod == "POST" }.count, 1)
        fixture.respond(#"{"success":false,"error":{"code":"SERVICE_UNAVAILABLE","message":"Still unavailable"}}"#, status: 503, at: 3)
    }

    func testScopedBackgroundUploadPatchAndDeleteUseOriginalWireIdentity() async throws {
        let admission = NoteBackgroundGeneration().admission(for: 0)
        prepareLinkAuth()
        let starts = (0..<4).map { expectation(description: "background request \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-link-token")
        let scope = NoteStoreScope(actorID: "link_actor", environmentID: fixture.baseURL)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try await NoteLocalStore.open(rootURL: root, scope: scope)
        addTeardownBlock { try await store.close(); try FileManager.default.removeItem(at: root) }
        let snapshot = NoteRemoteSnapshot(assetID: "asset", syncToken: "token", body: .init(content: "fixture"), lifecycle: .active, isPublic: false)
        let imported = try await store.applyRemote(snapshot, localID: nil, expectedGeneration: nil)
        let localID = try XCTUnwrap(imported?.localID)
        let bytes = try XCTUnwrap(Data(base64Encoded: "/9j/4QAiRXhpZgAASUkqAAgAAAABABIBAwABAAAABgAAAAAAAAD/4AAQSkZJRgABAgAAAQABAAD//gAQTGF2YzYyLjI4LjEwMgD/2wBDAAgEBAQEBAUFBQUFBQYGBgYGBgYGBgYGBgYHBwcICAgHBwcGBgcHCAgICAkJCQgICAgJCQoKCgwMCwsODg4RERT/xABMAAEBAAAAAAAAAAAAAAAAAAAABgEBAQAAAAAAAAAAAAAAAAAABgcQAQAAAAAAAAAAAAAAAAAAAAARAQAAAAAAAAAAAAAAAAAAAAD/wAARCAADAAIDASIAAhEAAxEA/9oADAMBAAIRAxEAPwCLAE1/f//Z"))
        let image = CardEditingImage(data: bytes, filename: "fixture.png", mimeType: "image/jpeg")
        let staged = try await store.stageBackground(localID: localID, assetID: "asset", baseline: 7, image: image, expected: nil, createPlaceholder: false, admission: admission)
        let command = try await store.advanceBackground(staged, assetID: "asset", phase: .submitted, admission: admission)
        let file = try XCTUnwrap(command.image)
        let ref = "med_1234567890abcdef"
        let content = APIEnvironment.mediaContentPath(ref)
        let display = content + "?asset_id=asset"
        func card(_ revision: Int, ref: String? = nil) -> String {
            var data: [String: Any] = ["id":"asset","owner_actor_id":"link_actor","background_revision":revision]
            if let ref { data["background_media_ref"] = ref }
            return String(decoding: try! JSONSerialization.data(withJSONObject: ["success":true,"data":data]), as: UTF8.self)
        }

        let read = Task { try await network.backgroundObservation(scope: scope, asset: "asset") }
        await fulfillment(of: [starts[0]], timeout: 4)
        guard fixture.count == 1 else { read.cancel(); return XCTFail("Missing owner read") }
        XCTAssertEqual(fixture.request().httpMethod, "GET")
        XCTAssertEqual(fixture.request().url?.path, "/api/cards/asset")
        fixture.respond(card(7))
        let prior = try await read.value
        XCTAssertEqual(prior.revision, 7)
        let upload = Task { try await network.uploadBackground(command, bytes: bytes) }
        await fulfillment(of: [starts[1]], timeout: 4)
        guard fixture.count == 2 else { upload.cancel(); return XCTFail("Missing upload") }
        let request = fixture.request(at: 1)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/media/upload")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), command.id.uuidString)
        XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data") == true)
        let descriptor: [String: Any] = ["bucket":"private","object_key":"test","media_ref":ref,"public_url":content,"mime":file.mimeType,
            "size_bytes":bytes.count,"width":3,"height":2,"sha256":file.sha256,"upload_kind":"background"]
        fixture.respond(String(decoding: try JSONSerialization.data(withJSONObject: ["success":true,"data":descriptor]), as: UTF8.self), status: 201, at: 1)
        let verified = try await upload.value
        let linked = try await store.advanceBackground(command, assetID: "asset", phase: .attachedRef, ref: verified, admission: admission)
        let patch = Task { try await network.writeBackground(linked) }
        await fulfillment(of: [starts[2]], timeout: 4)
        guard fixture.count == 3 else { patch.cancel(); return XCTFail("Missing attachment") }
        let patchRequest = fixture.request(at: 2)
        XCTAssertEqual(patchRequest.url?.path, "/api/cards/asset/background")
        XCTAssertEqual(patchRequest.httpMethod, "PATCH")
        XCTAssertEqual(patchRequest.value(forHTTPHeaderField: "If-Match"), "\"7\"")
        let data: Data
        if let body = patchRequest.httpBody { data = body }
        else {
            let stream = try XCTUnwrap(patchRequest.httpBodyStream)
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            let count = stream.read(&buffer, maxLength: buffer.count)
            data = Data(buffer.prefix(max(0,count)))
        }
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: data), ["background_media_ref":ref])
        fixture.respond(card(8, ref: display), at: 2)
        let current = try await patch.value
        XCTAssertEqual(current.displayRef, display)
        try await store.retireBackground(linked, current: current, admission: admission)
        let removal = try await store.stageBackground(localID: localID, assetID: "asset", baseline: 8, image: nil, expected: nil, createPlaceholder: false, admission: admission)
        let frozen = try await store.advanceBackground(removal, assetID: "asset", phase: .submitted, admission: admission)
        let clear = Task { try await network.writeBackground(frozen) }
        await fulfillment(of: [starts[3]], timeout: 4)
        guard fixture.count == 4 else { clear.cancel(); return XCTFail("Missing removal") }
        XCTAssertEqual(fixture.request(at: 3).httpMethod, "DELETE")
        XCTAssertEqual(fixture.request(at: 3).value(forHTTPHeaderField: "If-Match"), "\"8\"")
        fixture.respond(card(9), at: 3)
        let absent = try await clear.value
        XCTAssertNil(absent.displayRef)
        XCTAssertEqual(absent.revision, 9)
    }

    private func pinFixture() async throws -> (LocalNotesController, NoteStoreScope, ToggleCardPinResponse) {
        prepareLinkAuth()
        let scope = try XCTUnwrap(AuthManager.shared.currentNoteScope)
        let library = NoteLibraryStore(rootURL: linkJournalDirectory(), service: { HomeOfflineTransport(scope: $0) })
        await library.configure(scope: scope, cloudEnabled: true)
        let owner = LocalNotesController(library: library, access: { (scope, true) })
        let json = #"{"id":"remote","content":"","is_public":false,"tags":[],"created_at":"now","updated_at":"now","favorite_count":0,"like_count":0,"view_count":0,"comment_count":0,"rate":0,"is_pinned":true,"pinned_at":"now"}"#
        let card = try JSONDecoder().decode(Card.self, from: Data(json.utf8))
        return (owner, scope, .init(success: true, message: nil, data: card, errorCode: nil))
    }

    func testPinAcceptsRemoteOnlyCanonicalCardAndDeniesUnsyncedLocalRows() async throws {
        let (owner, scope, response) = try await pinFixture()
        let draft = try await owner.library.save(identifier: nil, createID: "unsent", body: .init(content: "Fixture"), scope: scope)
        for id in [NoteLibraryStore.identifier(draft), "local-note:unbound"] {
            do {
                _ = try await owner.setPinned(identifier: id, isPinned: true) { _, complete in
                    XCTFail("Dispatched an unbound local row")
                    complete(.success(response))
                }
                XCTFail("Accepted an unbound local row")
            } catch NoteLocalStoreError.invalidScope {}
        }
        let commit = try await owner.setPinned(identifier: "remote", isPinned: true) { asset, complete in
            XCTAssertEqual(asset, "remote")
            complete(.success(response))
        }
        XCTAssertEqual(commit, .pin(cardID: "remote", isPinned: true, pinnedAt: "now"))
        XCTAssertFalse(owner.library.notes.contains { $0.serverAssetID == "remote" })
    }

    func testPinRejectsCanonicalReplyAfterSameActorSessionOrLibraryScopeChanges() async throws {
        let (owner, scope, response) = try await pinFixture()
        do {
            _ = try await owner.setPinned(identifier: "remote", isPinned: true) { _, complete in
                self.prepareLinkAuth()
                complete(.success(response))
            }
            XCTFail("Accepted the previous login’s response")
        } catch NoteLocalStoreError.invalidScope {}
        let other = NoteStoreScope(actorID: "another-fixture", environmentID: scope.environmentID)
        do {
            _ = try await owner.setPinned(identifier: "remote", isPinned: true) { _, complete in
                Task { @MainActor in
                    await owner.library.configure(scope: other, cloudEnabled: false)
                    complete(.success(response))
                }
            }
            XCTFail("Accepted the previous library’s response")
        } catch NoteLocalStoreError.invalidScope {}
        XCTAssertEqual(owner.library.scope, other)
        XCTAssertTrue(owner.library.notes.isEmpty)
    }

    func testCanceledPolicyResponseCannotSettleTheRecoveredRequest() async throws {
        prepareLinkAuth()
        let started = expectation(description: "privacy command dispatched")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let scope = NoteStoreScope(actorID: "link_actor", environmentID: fixture.baseURL)
        let token = "vp1." + String(repeating: "A", count: 43)
        let bytes = try JSONSerialization.data(withJSONObject: ["success": true, "data": ["current_policy":
            ["asset_id": "source", "space_id": NSNull(), "visibility": "PRIVATE", "policy_token": token]]])
        let policy = try NotePrivacyWire.decode(status: 200, data: bytes, assetID: "source")
        let directory = linkJournalDirectory()
        let journal = NotePrivacyJournal(directory: directory)
        let attempt = try await journal.begin(scope: scope, path: APIEnvironment.visibilityPath(assetID: "source"), observed: policy, desired: .PUBLIC)
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-link-token")
        let operation = Task { try await network.notePrivacyRequest(scope: scope, assetID: "source", command: attempt) }
        await fulfillment(of: [started], timeout: 5)
        let request = try XCTUnwrap(fixture.count == 1 ? fixture.request() : nil)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/assets/source/visibility")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), attempt.requestID.uuidString)
        operation.cancel()
        fixture.respond("{}")
        do { _ = try await operation.value; XCTFail("Canceled request accepted") } catch is CancellationError {}
        let retained = try await NotePrivacyJournal(directory: directory).pending(scope: scope, assetID: "source")
        XCTAssertEqual(retained, attempt)
    }

    func testBodyEditingAdapterExcludesPrivacyFromTransport() async throws {
        let started = expectation(description: "body update")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let service = NetworkCoreCardEditingService(network: NetworkManager(baseURL: fixture.baseURL, session: fixture.session))
        let operation = Task { try await service.update(cardID: "source",
            draft: CardEditingDraft(title: "title", content: "body", tags: [], isPublic: true)) }
        await fulfillment(of: [started], timeout: 5)
        let request = try XCTUnwrap(fixture.count == 1 ? fixture.request() : nil)
        let bytes: Data
        if let body = request.httpBody { bytes = body }
        else {
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let length = stream.read(&buffer, maxLength: buffer.count)
            XCTAssertGreaterThan(length, 0)
            bytes = Data(buffer.prefix(max(0, length)))
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertNil(body["is_public"])
        XCTAssertEqual(body["content"] as? String, "body")
        fixture.respond(HTTPFixture.detail)
        _ = try? await operation.value
    }

    private func purgeReceipt(_ key: String, cleanup: String = "PENDING") -> String {
        #"{"success":true,"data":{"asset_id":"source","request_id":"\#(key)","state":"ERASED","activity_id":"purge_activity","action_log_id":"purge_log","certificate_id":"certificate","cleanup_state":"\#(cleanup)"}}"#
    }

    func testPurgeLostAckAndWrongReceiptRetryTheFrozenBytesAndExactIdentity() async throws {
        prepareLinkAuth()
        let starts = (0..<3).map { expectation(description: "purge request \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let attempt = try NotePurgeWriteAttempt(scope: NoteStoreScope(actorID: "link_actor", environmentID: fixture.baseURL),
            assetID: "source", localID: "local_note", localGeneration: 2, baseSyncToken: "displayed_trash")
        for index in 0..<3 {
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            network.setAuthToken("synthetic-link-token")
            let operation = Task { try await network.permanentlyDeleteNote(attempt) }
            await fulfillment(of: [starts[index]], timeout: 5)
            guard fixture.count > index else { operation.cancel(); _ = try await operation.value; throw URLError(.timedOut) }
            let request = fixture.request(at: index)
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.path, "/api/cards/trash/source/permanent")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), attempt.requestID)
            // URLProtocol exposes upload bytes as a stream on some runtimes;
            // the frozen body itself is covered through SQLite reopen tests.
            if let bytes = request.httpBody { XCTAssertEqual(bytes, attempt.requestBody) }
            if index == 0 { fixture.fail(at: index) }
            else { fixture.respond(purgeReceipt(index == 1 ? "wrong_key" : attempt.requestID), at: index) }
            if index < 2 {
                do { _ = try await operation.value; XCTFail("Unverified erase acknowledged") } catch {}
            } else {
                let receipt = try await operation.value
                XCTAssertEqual(receipt.requestID, attempt.requestID)
                XCTAssertEqual(receipt.cleanupState, .pending)
            }
        }
    }

    func testPurgeSameActorNewSessionRejectsLateResponse() async throws {
        prepareLinkAuth()
        let started = expectation(description: "purge request")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let attempt = try NotePurgeWriteAttempt(scope: NoteStoreScope(actorID: "link_actor", environmentID: fixture.baseURL),
            assetID: "source", localID: "local_note", localGeneration: 2, baseSyncToken: "displayed_trash")
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-link-token")
        let operation = Task { try await network.permanentlyDeleteNote(attempt) }
        await fulfillment(of: [started], timeout: 5)
        guard fixture.count > 0 else { operation.cancel(); _ = try await operation.value; throw URLError(.timedOut) }
        prepareLinkAuth()
        fixture.respond(purgeReceipt(attempt.requestID))
        do { _ = try await operation.value; XCTFail("Previous login response accepted") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testPurgeUnknownCleanupReceiptIsRejected() async throws {
        prepareLinkAuth()
        let started = expectation(description: "purge request")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let attempt = try NotePurgeWriteAttempt(scope: NoteStoreScope(actorID: "link_actor", environmentID: fixture.baseURL),
            assetID: "source", localID: "local_note", localGeneration: 2, baseSyncToken: "displayed_trash")
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-link-token")
        let operation = Task { try await network.permanentlyDeleteNote(attempt) }
        await fulfillment(of: [started], timeout: 5)
        guard fixture.count > 0 else { operation.cancel(); _ = try await operation.value; throw URLError(.timedOut) }
        fixture.respond(purgeReceipt(attempt.requestID, cleanup: "UNKNOWN"))
        do { _ = try await operation.value; XCTFail("Unknown cleanup state accepted") } catch {}
    }

    func testIncomingSourceKeepsDirectionAndLinkTypeAfterHydration() throws {
        let wire = Data(#"{"incoming_links":[{"note_link_id":"source-b","source_asset_id":"B","target_asset_id":"D","link_type":"MERGED","created_at":"2026-12-15T00:00:00Z"}],"outgoing_links":[{"note_link_id":"manual-b","source_asset_id":"D","target_asset_id":"B","link_type":"MANUAL","created_at":"2026-12-15T00:00:00Z"}]}"#.utf8)
        let decoded = try JSONDecoder().decode(CardLinksData.self, from: wire)
        for data in [decoded, try JSONDecoder().decode(CardLinksData.self, from: JSONEncoder().encode(decoded))] {
            XCTAssertEqual(data.incomingLinks.first?.linkedCardId, "B")
            XCTAssertEqual(data.incomingLinks.first?.linkType, "MERGED")
            XCTAssertEqual(data.outgoingLinks.first?.linkType, "MANUAL")
        }
    }

    private func linkJournalDirectory() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func linkReceipt(_ key: String) -> String {
        #"{"success":true,"data":{"note_link_id":"exact_link","source_asset_id":"source","target_asset_id":"target","created_at":"2026-11-21T00:00:00Z","state":"ACTIVE","client_request_id":"\#(key)","activity_id":"original_activity","action_log_id":"original_log"}}"#
    }

    func testLinkLostAckAndMismatchedSuccessRetainTheExactRequestAcrossReopen() async throws {
        prepareLinkAuth()
        let starts = (0..<3).map { expectation(description: "link request \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let root = linkJournalDirectory()
        var originalKey: String?
        for index in 0..<3 {
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session,
                linkWriteJournal: NoteLinkWriteJournal(directory: root))
            network.setAuthToken("synthetic-link-token")
            let operation = Task { try await network.createCardLink(cardId: "source", reques: LinkRequest(linkedCardId: "target")) }
            await fulfillment(of: [starts[index]], timeout: 5)
            guard fixture.count > index else {
                operation.cancel()
                _ = try await operation.value
                throw URLError(.timedOut)
            }
            let key = try XCTUnwrap(fixture.request(at: index).value(forHTTPHeaderField: "Idempotency-Key"))
            if let originalKey { XCTAssertEqual(key, originalKey) } else { originalKey = key }
            if index == 0 { fixture.fail(at: index) }
            else { fixture.respond(linkReceipt(index == 1 ? "wrong_key" : key), status: 201, at: index) }
            if index < 2 {
                do { _ = try await operation.value; XCTFail("An unconfirmed receipt must retain the request") } catch {}
            } else {
                let value = try await operation.value
                XCTAssertEqual(value.data.linkId, "exact_link")
            }
        }
        let nextAttempt = try await NoteLinkWriteJournal(directory: root).begin(apiBaseURL: fixture.baseURL, actorID: "link_actor", operation: .link, sourceID: "source", targetID: "target")
        XCTAssertNotEqual(nextAttempt.requestID, originalKey)
    }

    func testLinkAccountChangeRejectsLateReceiptWithoutClearingOriginalPendingRequest() async throws {
        prepareLinkAuth()
        let started = expectation(description: "link request")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let root = linkJournalDirectory()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session,
            linkWriteJournal: NoteLinkWriteJournal(directory: root))
        network.setAuthToken("synthetic-link-token")
        let operation = Task { try await network.createCardLink(cardId: "source", reques: LinkRequest(linkedCardId: "target")) }
        await fulfillment(of: [started], timeout: 5)
        guard fixture.count > 0 else {
            operation.cancel()
            _ = try await operation.value
            throw URLError(.timedOut)
        }
        let key = try XCTUnwrap(fixture.request().value(forHTTPHeaderField: "Idempotency-Key"))
        AuthManager.shared.installUITestSession(token: "other-token", actorID: "other_actor", email: "other@fixture.invalid", username: "Other", createdAt: "2026-11-21T00:00:00Z")
        fixture.respond(linkReceipt(key), status: 201)
        do { _ = try await operation.value; XCTFail("The previous account cannot deliver into the new session") }
        catch is CancellationError {} catch { XCTFail("Expected session cancellation, got \(error)") }
        let retained = try await NoteLinkWriteJournal(directory: root).begin(apiBaseURL: fixture.baseURL, actorID: "link_actor", operation: .link, sourceID: "source", targetID: "target")
        XCTAssertEqual(retained.requestID, key)
    }

    func testUnlinkLostAckResolvesOriginalIdentityBeforeTheReplacement() async throws {
        prepareLinkAuth()
        let starts = (0..<3).map { expectation(description: "unlink request \($0)") }
        let next = OSAllocatedUnfairLock(initialState: 0)
        let fixture = HTTPFixture(onStart: {
            let index = next.withLock { value in defer { value += 1 }; return value }
            if index < starts.count { starts[index].fulfill() }
        })
        let root = linkJournalDirectory()
        var originalKey: String?
        for index in 0..<3 {
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session,
                linkWriteJournal: NoteLinkWriteJournal(directory: root))
            network.setAuthToken("synthetic-link-token")
            let operation = Task { try await network.deleteCardLink(cardId: "source", linkedCardId: "target",
                noteLinkID: index == 0 ? "old_link" : "replacement") }
            await fulfillment(of: [starts[index]], timeout: 5)
            guard fixture.count > index else {
                operation.cancel()
                _ = try await operation.value
                throw URLError(.timedOut)
            }
            let request = fixture.request(at: index)
            let key = try XCTUnwrap(request.value(forHTTPHeaderField: "Idempotency-Key"))
            let exact = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "note_link_id" })?.value)
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(exact, index < 2 ? "old_link" : "replacement")
            if index == 0 { originalKey = key; fixture.fail(at: index) }
            else {
                fixture.respond(#"{"success":true,"data":{"note_link_id":"\#(exact)","source_asset_id":"source","target_asset_id":"target","removed":true,"client_request_id":"\#(key)","activity_id":"original_activity","action_log_id":"original_log"}}"#, at: index)
            }
            if index < 2 {
                XCTAssertEqual(key, originalKey)
                do { _ = try await operation.value; XCTFail("A recovered old unlink cannot acknowledge the replacement") }
                catch let error as NetworkError where index == 1 {
                    guard case .api(_, let code, _, _) = error else { return XCTFail("Expected recovery result") }
                    XCTAssertEqual(code, "link_previous_request_recovered")
                } catch { if index == 1 { XCTFail("Unexpected recovery result: \(error)") } }
            } else {
                XCTAssertNotEqual(key, originalKey)
                let response = try await operation.value
                XCTAssertEqual(response.data?.noteLinkID, "replacement")
            }
        }
    }

    func testCurrentImportContractDecodesWithoutRetiredSoulFields() throws {
        // Current Go DTO: recovery identity, file lifecycle, and RFC3339 dates.
        let summary = #"{"job_id":"job_live","client_request_id":"req_live","status":"running","total_files":2,"imported_count":0,"updated_count":0,"skipped_count":0,"failed_count":0,"created_at":"2026-11-20T16:35:00.123456Z"}"#
        let decoded = try JSONDecoder().decode(
            NoteImportJobListResponse.self,
            from: Data("{\"jobs\":[\(summary)]}".utf8)
        )
        let jobs = try NetworkNoteImportService.mapJobs(decoded)
        XCTAssertEqual(jobs.first?.clientRequestID, "req_live")
        XCTAssertEqual(jobs.first?.status.rawValue, "running")
        XCTAssertEqual(jobs.first?.isSettled, false)

        let detail = #"{"job_id":"job_live","client_request_id":"req_live","status":"done","total_files":2,"imported_count":1,"updated_count":0,"skipped_count":0,"failed_count":1,"created_at":"2026-11-20T16:35:00.123456Z","completed_at":"2026-11-20T16:36:00Z","items":[{"source_key":"good","original_filename":"note.md","original_format":"markdown","asset_id":"asset_live","asset_version_id":"version_live","status":"imported"},{"source_key":"empty","original_filename":"empty.md","original_format":"markdown","status":"failed","error_message":"Import could not be completed."}]}"#
        let value = try NetworkNoteImportService.mapJob(
            JSONDecoder().decode(NoteImportJobDetailResponse.self, from: Data(detail.utf8))
        )
        XCTAssertTrue(value.isSettled)
        XCTAssertEqual(value.clientRequestID, "req_live")
        XCTAssertEqual(value.importedCount, 1)
        XCTAssertEqual(value.failedCount, 1)
        XCTAssertEqual(value.items.first?.assetVersionID, "version_live")
        XCTAssertEqual(value.items.last?.status.rawValue, "failed")
    }

    func testChatStreamKeepsFrameOrderAndDeliversOnMain() async {
        let started = expectation(description: "stream started")
        let completed = expectation(description: "stream completed")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        var ids: [String] = []
        let token = network.streamConversationEvents(conversationId: "chat", lastEventID: "9")
            .sink(receiveCompletion: { completion in
                XCTAssertTrue(Thread.isMainThread)
                if case .failure(let error) = completion { XCTFail("\(error)") }
                completed.fulfill()
            }, receiveValue: { event in
                XCTAssertTrue(Thread.isMainThread)
                ids.append(event.id ?? "missing")
            })
        await fulfillment(of: [started], timeout: 3)
        let frames = (10..<510).map { "event: agent.thinking\nid: \($0)\ndata: {\"source_message_id\":\"synthetic\"}\n\n" }.joined()
        fixture.respond(frames, contentType: "text/event-stream")
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(ids, (10..<510).map(String.init))
        withExtendedLifetime(token) {}
    }

    func testCancelChatStreamCancelsTransportAndRejectsLateFrames() async {
        let started = expectation(description: "stream started")
        let canceled = expectation(description: "transport canceled")
        let fixture = HTTPFixture(onStart: { started.fulfill() }, onStop: { canceled.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let token = network.streamConversationEvents(conversationId: "chat", lastEventID: nil)
            .sink(receiveCompletion: { _ in XCTFail("Canceled stream delivered completion") }, receiveValue: { _ in XCTFail("Canceled stream delivered a frame") })
        await fulfillment(of: [started], timeout: 3)
        token.cancel()
        await fulfillment(of: [canceled], timeout: 3)
        fixture.respond("event: agent.thinking\nid: 1\ndata: {}\n\n", contentType: "text/event-stream")
    }

    private struct Probe: Codable {
        let decodedOnMain: Bool
        init(from decoder: Decoder) throws {
            _ = try decoder.container(keyedBy: Keys.self).decode(Bool.self, forKey: .success)
            decodedOnMain = Thread.isMainThread
        }
        enum Keys: String, CodingKey { case success }
    }

    func testDecodeLeavesMainAndDeliveryReturnsToMain() async {
        let started = expectation(description: "started")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let done = expectation(description: "done")
        let token = network.request(endpoint: "/probe", responseType: Probe.self).sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: {
            XCTAssertFalse($0.decodedOnMain)
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(network.isLoading)
        })
        await fulfillment(of: [started], timeout: 3)
        fixture.respond(#"{"success":true}"#)
        await fulfillment(of: [done], timeout: 3)
        withExtendedLifetime(token) {}
    }

    func testErrorMappingsAndMainThreadAlert() async {
        let cases: [(Int, String, Bool, String)] = [
            (200, "not-json", false, "decode"),
            (401, #"{"error_code":"UNAUTHORIZED","message":"Expired"}"#, false, "unauthorized"),
            (409, #"{"success":false,"error_code":"CONFLICT","message":"Conflict"}"#, false, "api:409"),
            (401, #"{"success":false,"error_code":"INVALID_CREDENTIALS","message":"Invalid"}"#, true, "api:401"),
            (200, #"{"success":false,"error_code":"INVALID_CREDENTIALS","message":"Invalid"}"#, true, "api:200")
        ]
        for (status, body, credential, expected) in cases {
            let started = expectation(description: "started")
            let done = expectation(description: "done")
            let fixture = HTTPFixture(onStart: { started.fulfill() })
            var alertCount = 0
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session, errorPresenter: { _ in
                XCTAssertTrue(Thread.isMainThread); alertCount += 1
            })
            network.setAuthToken("synthetic")
            let token = network.request(endpoint: "/probe", responseType: Probe.self, isCredentialExchange: credential)
                .sink(receiveCompletion: {
                    XCTAssertTrue(Thread.isMainThread)
                    XCTAssertFalse(network.isLoading)
                    guard case .failure(let error) = $0 else { XCTFail("Expected failure"); done.fulfill(); return }
                    let actual: String
                    switch error {
                    case .decodingError: actual = "decode"
                    case .unauthorized: actual = "unauthorized"
                    case .api(let code, _, _, _): actual = "api:\(code)"
                    default: actual = "unexpected"
                    }
                    XCTAssertEqual(actual, expected)
                    done.fulfill()
                }, receiveValue: { _ in XCTFail("Unexpected value") })
            await fulfillment(of: [started], timeout: 3)
            fixture.respond(body, status: status)
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(alertCount, status >= 400 ? 1 : 0)
            withExtendedLifetime(token) {}
        }
    }

    func testClearedAuthenticationSuppressesStale401Alert() async {
        let started = expectation(description: "started")
        let done = expectation(description: "done")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session, errorPresenter: { _ in XCTFail("Stale alert") })
        network.setAuthToken("synthetic")
        let token = network.request(endpoint: "/probe", responseType: Probe.self).sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in XCTFail() })
        await fulfillment(of: [started], timeout: 3)
        network.clearAuthToken()
        fixture.respond(#"{"error_code":"UNAUTHORIZED","message":"Expired"}"#, status: 401)
        await fulfillment(of: [done], timeout: 3)
        withExtendedLifetime(token) {}
    }

    func testMediaUploadDeliversSuccessAndFailureOnMain() async {
        for success in [true, false] {
            let started = expectation(description: "started")
            let done = expectation(description: "done")
            let fixture = HTTPFixture(onStart: { started.fulfill() })
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            let token = network.uploadCardMedia(data: Data([1,2,3]), filename: "fixture.jpg", mimeType: "image/jpeg").sink(receiveCompletion: {
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertFalse(network.isLoading)
                if success {
                    if case .failure = $0 { XCTFail("Unexpected failure") }
                } else {
                    guard case .failure(.serverError(0, _)) = $0 else { XCTFail("Mapping changed"); done.fulfill(); return }
                }
                done.fulfill()
            }, receiveValue: { value in XCTAssertTrue(success); XCTAssertTrue(value.success); XCTAssertTrue(Thread.isMainThread) })
            await fulfillment(of: [started], timeout: 3)
            fixture.respond(success ? #"{"success":true}"# : #"{"success":false,"message":"Cannot upload"}"#)
            await fulfillment(of: [done], timeout: 3)
            withExtendedLifetime(token) {}
        }
    }

    func testMutationRemainsEagerAndTwoSubscribersShareOneWrite() async {
        let started = expectation(description: "started")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        let publisher = network.request(endpoint: "/mutation", method: .post, responseType: Probe.self)
        await fulfillment(of: [started], timeout: 3)
        let done = expectation(description: "both"); done.expectedFulfillmentCount = 2
        let one = publisher.sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in })
        let two = publisher.sink(receiveCompletion: { _ in done.fulfill() }, receiveValue: { _ in })
        fixture.respond(#"{"success":true}"#)
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(fixture.count, 1)
        withExtendedLifetime((one, two)) {}
    }

    func testAsyncServiceCanRequestFromWorkerAndResumeMappingOffMain() async throws {
        let fixture = HTTPFixture()
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-interest")
        let service = NetworkCoreInterestSelectionService(network: network)
        let operation = Task.detached {
            XCTAssertFalse(Thread.isMainThread)
            let domains = try await service.fetchOptions()
            XCTAssertFalse(Thread.isMainThread)
            return domains
        }
        let request = try await waitForDeletionRequest(fixture, at: 0)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-interest")
        fixture.respond(#"{"success":true,"data":{"domains":["science","design"]}}"#)
        let domains = try await operation.value
        XCTAssertEqual(domains, ["science", "design"])
        XCTAssertEqual(fixture.count, 1)
    }

    func testPublisherBridgeKeepsImmediateValueEmptyCompletionAndFailure() async throws {
        let cached = Future<Int, NetworkError> { $0(.success(7)) }
            .handleEvents(receiveSubscription: { _ in XCTAssertTrue(Thread.isMainThread) })
            .eraseToAnyPublisher()
        let value = try await NetworkManager.firstValue(cached)
        XCTAssertEqual(value, 7)
        let empty = try await NetworkManager.firstValue(Empty<Int, NetworkError>().eraseToAnyPublisher())
        XCTAssertNil(empty)
        do {
            _ = try await NetworkManager.firstValue(Fail<Int, NetworkError>(error: .timeout).eraseToAnyPublisher())
            XCTFail("Expected original transport failure")
        } catch NetworkError.timeout {} catch { XCTFail("Unexpected: \(error)") }
    }

    func testPublisherBridgeCancellationReleasesSubscriptionOnMain() async throws {
        let started = expectation(description: "subscribed")
        let cancelled = expectation(description: "cancelled")
        let subject = PassthroughSubject<Int, NetworkError>()
        let operation = Task {
            try await NetworkManager.firstValue(subject.handleEvents(
                receiveSubscription: { _ in started.fulfill() },
                receiveCancel: { XCTAssertTrue(Thread.isMainThread); cancelled.fulfill() }
            ).eraseToAnyPublisher())
        }
        await fulfillment(of: [started], timeout: 3)
        operation.cancel()
        let result = try await operation.value
        XCTAssertNil(result)
        await fulfillment(of: [cancelled], timeout: 3)
        subject.send(1)
    }

    func testRawShareResponseCrossesOnlyAsDataToWorker() async throws {
        let started = expectation(description: "started")
        let fixture = HTTPFixture(onStart: { started.fulfill() })
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-share-token")
        let service = NetworkCoreShareService(network: network)
        let operation = Task.detached {
            try await service.artifactImage(cardID: "card", artifactID: "image")
        }
        await fulfillment(of: [started], timeout: 3)
        guard fixture.count == 1 else {
            operation.cancel()
            _ = try await operation.value
            return XCTFail("Expected authenticated share image request")
        }
        XCTAssertEqual(fixture.request().value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-share-token")
        fixture.respond("synthetic-image-bytes", contentType: "image/png")
        let bytes = try await operation.value
        XCTAssertEqual(bytes, Data("synthetic-image-bytes".utf8))
        XCTAssertEqual(fixture.count, 1)
    }

    func testCommunityMergeCreateAndCommitEncodeDeterministically() throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/merge"))
        let create = MergeCardsRequest(sources: [
            MergeSourceRef(assetId: "C", versionId: "v2"),
            MergeSourceRef(assetId: "A", versionId: "v1")
        ], idemKey: "start")
        let commit = CommitMergeJobRequest(revision: 3, artifactHash: "digest", idemKey: "save")
        let first = try NetworkManager.mergeCommandEncoding(create).encode(URLRequest(url: url), with: nil)
        let last = try NetworkManager.mergeCommandEncoding(commit).encode(URLRequest(url: url), with: nil)
        XCTAssertEqual(first.httpBody, Data(#"{"idemKey":"start","sources":[{"assetId":"C","versionId":"v2"},{"assetId":"A","versionId":"v1"}]}"#.utf8))
        XCTAssertEqual(last.httpBody, Data(#"{"artifactHash":"digest","idemKey":"save","revision":3}"#.utf8))
    }

    func testMergeRequestEncodingRetainsCanonicalBytesOutsideMainActor() async throws {
        let document = Data(#"{"schemaVersion":"card_doc.v1","blocks":[{"id":"blk_body","type":"paragraph","content":[{"type":"text","text":"retained body"}]}],"meta":{}}"#.utf8)
        let operation = Task.detached {
            let dto = try MergeArtifactSaveRequestDTO(baseRevision: 3, baseHash: "base",
                idemKey: "stable", documentJSON: document, tags: ["science"])
            let encoding = try NetworkManager.mergeArtifactEncoding(dto)
            XCTAssertFalse(Thread.isMainThread)
            let request = try encoding.encode(URLRequest(url: URL(string: "https://fixture.invalid/artifact")!), with: nil)
            XCTAssertEqual(request.httpBody, try dto.canonicalBody())
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["baseRevision"] as? Int, 3)
            XCTAssertEqual(body["idemKey"] as? String, "stable")
            XCTAssertEqual(body["tags"] as? [String], ["science"])
            XCTAssertNil(body["rate"])
        }
        try await operation.value
    }
}

extension XCTestCase {
    @MainActor
    func prepareLinkAuth() {
        let auth = AuthManager.shared
        let previousUser = auth.currentUser
        let previousToken = auth.authToken
        let previousAccess = auth.accessState
        let wasVerified = auth.canEnterProduct
        addTeardownBlock {
            await MainActor.run {
                if wasVerified, let user = previousUser, let token = previousToken, let access = previousAccess {
                    auth.saveUserSession(AuthResponse(success: true, message: nil, data: AuthResponseData(
                        token: token, user: user, isNewUser: false, productAccess: access)))
                } else if let user = previousUser, let token = previousToken {
                    auth.installUITestSession(token: token, actorID: user.id, email: user.email, username: user.username, createdAt: user.createdAt)
                } else {
                    auth.invalidateLocalSession()
                }
                auth.applyAccess(previousAccess ?? AccessState(mode: "", status: "", scope: nil, reasonCode: nil))
            }
        }
        auth.saveUserSession(AuthResponse(success: true, message: nil, data: AuthResponseData(
            token: "synthetic-link-token",
            user: User(id: "link_actor", username: "Link", email: "link@fixture.invalid",
                       avatar: nil, bio: nil, credit: 0, createdAt: "2026-11-21T00:00:00Z"),
            isNewUser: false,
            productAccess: AccessState(mode: "private_beta", status: "allowed", scope: "product_full", reasonCode: nil))))
        XCTAssertTrue(auth.canEnterProduct)
    }
}

@MainActor
final class NetworkShareIdentityTests: XCTestCase {
    private let localID = "local-note:retained-note"
    private let previewJSON = #"{"noteId":"ast_server","noteVersionId":"version","artifactKind":"vertical-card","artifact":{"id":"artifact","kind":"vertical-card","imageUrl":"/image","contentType":"image/png","width":1080,"height":1350,"status":"ready"},"actions":{"canDownload":true,"canNativeShare":true,"canCopyLink":true,"canShareToX":true}}"#
    private let pinJSON = #"{"noteId":"ast_server","noteVersionId":"version","artifactId":"artifact","artifactKind":"vertical-card"}"#

    private final class Identity {
        var value: String?
        var requested: [String] = []
        init(_ value: String?) { self.value = value }
        func resolve(_ id: String) -> String? { requested.append(id); return value }
    }

    private func service(_ fixture: HTTPFixture, identity: Identity) -> NetworkCoreShareService {
        let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
        network.setAuthToken("synthetic-share-token")
        return NetworkCoreShareService(network: network, resolveLocalCardID: { identity.resolve($0) })
    }

    func testReaderAndOwnerLinksNeedOnlyTheCurrentNote() async throws {
        let fixture = HTTPFixture()
        let local = localID
        let service = service(fixture, identity: Identity("ast_server"))
        let reader = try await response(fixture, path: "/api/cards/ast_server",
            body: #"{"success":true,"data":{"id":"ast_server","content":"held","is_public":true}}"#) {
            try await service.link(cardID: local)
        }
        XCTAssertEqual(reader.url.path, "/share/n/ast_server")
        let owner = try await response(fixture, path: "/api/cards/ast_server",
            body: #"{"success":true,"data":{"id":"ast_server","content":"held","is_owner":true,"is_public":false}}"#) {
            try await service.link(cardID: local)
        }
        XCTAssertEqual(owner.url.fragment, "/note/ast_server")
        XCTAssertEqual(fixture.count, 2)
    }

    func testSynchronizedLocalShareResolvesPreviewImageAndPin() async throws {
        let fixture = HTTPFixture()
        let identity = Identity("ast_server")
        let service = service(fixture, identity: identity)
        let local = localID
        let preview = try await response(fixture, path: "/api/cards/ast_server/share-preview", body: previewJSON) {
            try await service.preview(cardID: local)
        }
        XCTAssertEqual(preview.noteID, "ast_server")
        let image = try await response(fixture, path: "/api/cards/ast_server/share-artifacts/artifact/image", body: "png", contentType: "image/png") {
            try await service.artifactImage(cardID: local, artifactID: preview.artifact.id)
        }
        XCTAssertEqual(image, Data("png".utf8))
        let pin = try await response(fixture, path: "/api/cards/ast_server/share-artifacts/artifact/pin", method: "POST", body: pinJSON) {
            try await service.pinArtifact(cardID: local, artifactID: preview.artifact.id)
        }
        XCTAssertEqual(pin.noteID, "ast_server")
        XCTAssertEqual(pin.artifactID, preview.artifact.id)
        XCTAssertEqual(identity.requested, [local, local, local])
    }

    func testUnresolvedLocalShareNeverDispatchesAndRemoteIDsRemainUnchanged() async throws {
        let fixture = HTTPFixture()
        let identity = Identity(nil)
        let service = service(fixture, identity: identity)
        let local = localID
        await noDispatch(fixture) { _ = try await service.preview(cardID: local) }
        await noDispatch(fixture) { _ = try await service.artifactImage(cardID: local, artifactID: "artifact") }
        await noDispatch(fixture) { _ = try await service.pinArtifact(cardID: local, artifactID: "artifact") }
        XCTAssertEqual(fixture.count, 0)
        _ = try await response(fixture, path: "/api/cards/ast_direct/share-preview", body: previewJSON) {
            try await service.preview(cardID: "ast_direct")
        }
        XCTAssertEqual(identity.requested, [local, local, local])
    }

    func testShareRetryResolvesRecoveredIdentityAndPinRechecksEligibility() async throws {
        let fixture = HTTPFixture()
        let identity = Identity(nil)
        let service = service(fixture, identity: identity)
        let local = localID
        await noDispatch(fixture) { _ = try await service.preview(cardID: local) }
        identity.value = "ast_server"
        let preview = try await response(fixture, path: "/api/cards/ast_server/share-preview", body: previewJSON) {
            try await service.preview(cardID: local)
        }
        identity.value = nil
        await noDispatch(fixture) { _ = try await service.pinArtifact(cardID: local, artifactID: preview.artifact.id) }
        identity.value = "ast_server"
        let pin = try await response(fixture, path: "/api/cards/ast_server/share-artifacts/artifact/pin", method: "POST", body: pinJSON) {
            try await service.pinArtifact(cardID: local, artifactID: preview.artifact.id)
        }
        XCTAssertEqual(pin.artifactID, preview.artifact.id)
        XCTAssertEqual(identity.requested, [local, local, local, local])
    }

    func testShareDispatchRejectsRetiredSessionBeforeAndDuringResolution() async {
        for kind in ["preview", "image", "pin"] {
            for retireDuringResolution in [false, true] {
                let fixture = HTTPFixture()
                let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
                network.setAuthToken("share-account-A")
                let service = NetworkCoreShareService(network: network, resolveLocalCardID: { _ in
                    if retireDuringResolution { network.setAuthToken("share-account-B") }
                    return "ast_server"
                })
                if !retireDuringResolution { network.setAuthToken("share-account-B") }
                let local = localID
                await noDispatch(fixture, expected: .transport(code: "share_unauthorized")) {
                    switch kind {
                    case "preview": _ = try await service.preview(cardID: local)
                    case "image": _ = try await service.artifactImage(cardID: local, artifactID: "artifact")
                    default: _ = try await service.pinArtifact(cardID: local, artifactID: "artifact")
                    }
                }
            }
        }
    }

    func testShareSessionRetirementRejectsLatePreviewImageAndPin() async throws {
        for kind in ["preview", "image", "pin"] {
            let fixture = HTTPFixture()
            let network = NetworkManager(baseURL: fixture.baseURL, session: fixture.session)
            network.setAuthToken("share-account-A")
            let service = NetworkCoreShareService(network: network, resolveLocalCardID: { _ in "ast_server" })
            let local = localID
            let task = Task { () -> CoreShareError? in
                do {
                    switch kind {
                    case "preview": _ = try await service.preview(cardID: local)
                    case "image": _ = try await service.artifactImage(cardID: local, artifactID: "artifact")
                    default: _ = try await service.pinArtifact(cardID: local, artifactID: "artifact")
                    }
                    return nil
                } catch let error as CoreShareError { return error }
                catch { return .transport(code: "unexpected_test_error") }
            }
            for _ in 0..<500 where fixture.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
            guard fixture.count == 1 else { task.cancel(); XCTFail("Expected original share request"); return }
            XCTAssertEqual(fixture.request().value(forHTTPHeaderField: "Authorization"), "Bearer share-account-A")
            network.setAuthToken("share-account-B")
            fixture.respond(kind == "preview" ? previewJSON : kind == "pin" ? pinJSON : "png",
                            contentType: kind == "image" ? "image/png" : "application/json")
            let error = await task.value
            XCTAssertEqual(error, .transport(code: "share_unauthorized"), "Late \(kind) survived session retirement")
            XCTAssertEqual(fixture.count, 1)
        }
    }

    private func response<T: Sendable>(
        _ fixture: HTTPFixture, path: String, method: String = "GET", body: String,
        contentType: String = "application/json",
        operation: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        let index = fixture.count
        let task = Task { try await operation() }
        for _ in 0..<500 where fixture.count == index { try await Task.sleep(for: .milliseconds(10)) }
        guard fixture.count == index + 1 else {
            task.cancel()
            XCTFail("Expected exactly one share request")
            throw CancellationError()
        }
        let request = fixture.request(at: index)
        XCTAssertEqual(request.url?.path, path)
        XCTAssertEqual(request.httpMethod, method)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-share-token")
        fixture.respond(body, at: index, contentType: contentType)
        return try await task.value
    }

    private func noDispatch(_ fixture: HTTPFixture, expected: CoreShareError = .transport(code: "note_not_yet_synced"), operation: @escaping @MainActor @Sendable () async throws -> Void) async {
        let index = fixture.count
        var completed = false
        let task = Task { () -> CoreShareError? in
            defer { completed = true }
            do { try await operation(); return nil }
            catch let error as CoreShareError { return error }
            catch { return .transport(code: "unexpected_test_error") }
        }
        for _ in 0..<500 where !completed && fixture.count == index { try? await Task.sleep(for: .milliseconds(10)) }
        if fixture.count > index {
            fixture.respond(#"{"code":"FORBIDDEN","message":"denied"}"#, status: 403, at: index)
        } else if !completed {
            task.cancel()
        }
        let error = await task.value
        XCTAssertEqual(fixture.count, index, "Unresolved local identity reached HTTP")
        XCTAssertEqual(error, expected)
    }
}
