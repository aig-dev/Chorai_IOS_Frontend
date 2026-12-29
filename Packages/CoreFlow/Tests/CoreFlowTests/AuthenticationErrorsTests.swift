import XCTest
@testable import CoreFlow

final class AuthenticationErrorsTests: XCTestCase {
    func testSignInAndProviderRateLimitsPreserveTheServerDelayOnlyForRateLimits() {
        XCTAssertEqual(AuthenticationErrorPresentation.signInMessage(
            statusCode: 429, errorCode: nil, retryAfterSeconds: 1
        ), "Too many sign-in attempts. Try again in 1 second.")
        XCTAssertEqual(AuthenticationErrorPresentation.signInMessage(
            statusCode: 429, errorCode: "RATE_LIMIT_EXCEEDED", retryAfterSeconds: 47
        ), "Too many sign-in attempts. Try again in 47 seconds.")
        XCTAssertFalse(AuthenticationErrorPresentation.signInMessage(
            statusCode: 429, errorCode: nil, retryAfterSeconds: 0
        ).contains("0 seconds"))
        XCTAssertEqual(AuthenticationErrorPresentation.signInMessage(
            statusCode: 403, errorCode: "PRODUCT_ACCESS_REQUIRED", retryAfterSeconds: 47
        ), "Private Beta access is required. Enter a Product Access Code to continue.")
    }

    func testRegistrationErrorReportsOnlyKnownFieldsAndKeepsTheCodeForCorrections() throws {
        let data = Data(#"{"success":false,"error_code":"CONFLICT","field":"username","message":"private detail"}"#.utf8)
        let parsed = try XCTUnwrap(APIErrorPayload.decode(from: data, statusCode: 409))
        XCTAssertEqual(parsed.field, .username)
        let conflict = RegistrationFeedback(status: 409, code: parsed.code, field: parsed.field)
        XCTAssertEqual(conflict.field, .username)
        XCTAssertFalse(conflict.message.contains("private detail"))
        XCTAssertTrue(conflict.message.contains("same email code"))
        XCTAssertEqual(RegistrationFeedback(status: 409, code: "CONFLICT", field: .email).field, .email)
        XCTAssertEqual(RegistrationFeedback(status: 403, code: "PRODUCT_ACCESS_REQUIRED").field, .accessCode)
        XCTAssertEqual(RegistrationFeedback(status: 422, code: "INVALID_VERIFICATION_CODE").field, .verificationCode)
        XCTAssertEqual(RegistrationFeedback(status: 400, code: "VALIDATION_ERROR", field: .password).field, .password)
        XCTAssertNil(RegistrationFeedback(status: 403, code: "ACCOUNT_DELETION_PENDING").field)
        let unknown = Data(#"{"success":false,"error_code":"CONFLICT","field":"unsupported"}"#.utf8)
        let legacy = try XCTUnwrap(APIErrorPayload.decode(from: unknown, statusCode: 409))
        XCTAssertNil(legacy.field)
        XCTAssertEqual(RegistrationFeedback(status: 409, code: legacy.code).field, .username)
    }

    func testRateLimitsShowServerDelayForSendingAndRegistrationWithoutBlamingTheCode() {
        for sendingCode in [false, true] {
            let result = RegistrationFeedback(status: 429, code: "RATE_LIMIT_EXCEEDED",
                                              retryAfterSeconds: 47, sendingCode: sendingCode)
            XCTAssertNil(result.field)
            XCTAssertTrue(result.message.contains("47 seconds"))
            XCTAssertFalse(result.message.contains("expired"))
        }
        let missing = RegistrationFeedback(status: 429, code: nil, retryAfterSeconds: 0)
        XCTAssertFalse(missing.message.contains("0 seconds"))
    }

    func testSignupFieldMappingSurvivesLegacyAndMalformedEnvelopes() throws {
        for field in [RegistrationField.username, .email, .accessCode, .verificationCode, .password, .referralCode] {
            let body = Data(#"{"error_code":"VALIDATION_ERROR","field":"\#(field.rawValue)"}"#.utf8)
            let payload = try XCTUnwrap(APIErrorPayload.decode(from: body, statusCode: 400))
            XCTAssertEqual(RegistrationFeedback(status: 400, code: payload.code, field: payload.field).field, field)
        }
        let body = Data(#"{"error_code":"PRODUCT_ACCESS_REQUIRED","field":{"unexpected":true}}"#.utf8)
        let payload = try XCTUnwrap(APIErrorPayload.decode(from: body, statusCode: 403))
        XCTAssertNil(payload.field)
        XCTAssertEqual(RegistrationFeedback(status: 403, code: payload.code, field: payload.field).field, .accessCode)
        XCTAssertNil(RegistrationFeedback(status: 500, code: "INTERNAL_ERROR", field: .verificationCode).field)
        XCTAssertEqual(RegistrationFeedback(status: 422, code: nil).field, .verificationCode)
    }

    func testAPIErrorPayloadDecodesFlatGoErrorCode() throws {
        let data = Data(
            #"{"success":false,"error_code":"UNAUTHORIZED","message":"invalid credentials"}"#.utf8
        )

        let payload = try XCTUnwrap(
            APIErrorPayload.decode(from: data, statusCode: 401)
        )

        XCTAssertEqual(payload.code, "UNAUTHORIZED")
        XCTAssertEqual(payload.message, "invalid credentials")
    }

    func testAPIErrorPayloadKeepsFlatFieldsWhenLegacyErrorHasAnotherShape() throws {
        let data = Data(
            #"{"success":false,"error":"unauthorized","error_code":"UNAUTHORIZED","message":"invalid credentials"}"#.utf8
        )

        let payload = try XCTUnwrap(
            APIErrorPayload.decode(from: data, statusCode: 401)
        )

        XCTAssertEqual(payload.code, "UNAUTHORIZED")
        XCTAssertEqual(payload.message, "invalid credentials")
    }

    func testAPIErrorPayloadRecognizesLegacySuccessfulHTTPErrorEnvelope() throws {
        let data = Data(
            #"{"success":false,"error_code":"PRODUCT_ACCESS_REQUIRED","message":"product access code is required or invalid"}"#.utf8
        )

        let payload = try XCTUnwrap(
            APIErrorPayload.decode(from: data, statusCode: 200)
        )

        XCTAssertEqual(payload.code, "PRODUCT_ACCESS_REQUIRED")
    }

    func testAPIErrorPayloadDecodesNestedErrorEnvelope() throws {
        let data = Data(
            #"{"error":{"code":"FORBIDDEN","message":"account is disabled"}}"#.utf8
        )

        let payload = try XCTUnwrap(
            APIErrorPayload.decode(from: data, statusCode: 403)
        )

        XCTAssertEqual(payload.code, "FORBIDDEN")
        XCTAssertEqual(payload.message, "account is disabled")
    }

    func testStoppedSparkRequiresAnExplicitNestedFailureCode() {
        let stopped = "SPARK_PROCESSING_STOPPED"
        func code(_ body: String) -> String? {
            APIErrorPayload.decode(from: Data(body.utf8), statusCode: 403)?.code
        }
        XCTAssertEqual(code(#"{"success":false,"error":{"code":"SPARK_PROCESSING_STOPPED"}}"#), stopped)
        for ambiguous in [
            #"{"success":false,"code":"SPARK_PROCESSING_STOPPED"}"#,
            #"{"success":false,"error":{"error_code":"SPARK_PROCESSING_STOPPED"}}"#,
            #"{"success":false,"error":{"code":" SPARK_PROCESSING_STOPPED "}}"#,
            #"{"success":true,"error":{"code":"SPARK_PROCESSING_STOPPED"}}"#,
            #"{"success":false,"error":{"code":"SPARK_PROCESSING_STOPPED","context":{"reason":"spark_commit_unknown","activity_id":"act_x"}}}"#
        ] {
            XCTAssertNotEqual(code(ambiguous), stopped)
        }
    }

    func testAPIErrorPayloadDoesNotMisclassifySuccessfulAuthentication() {
        let data = Data(
            #"{"success":true,"message":"Login successful","data":{"token":"token-1"}}"#.utf8
        )

        XCTAssertNil(APIErrorPayload.decode(from: data, statusCode: 200))
    }

    func testAPIErrorPayloadDoesNotTreatSuccessfulVerificationCodeAsError() {
        let data = Data(
            #"{"success":true,"message":"Verification code sent","code":"123456"}"#.utf8
        )

        XCTAssertNil(APIErrorPayload.decode(from: data, statusCode: 200))
    }

    func testPendingAccountSignInPointsToExplicitStatusCheck() {
        XCTAssertEqual(
            AuthenticationErrorPresentation.signInMessage(statusCode: 403, errorCode: "ACCOUNT_DELETION_PENDING"),
            "Account deletion requested. Check deletion status to see if you can restore your account."
        )
    }

    func testSignInPresentationMapsKnownFailureReasons() {
        XCTAssertEqual(
            AuthenticationErrorPresentation.signInMessage(
                statusCode: 401,
                errorCode: "UNAUTHORIZED"
            ),
            "Email or password is incorrect."
        )
        XCTAssertEqual(
            AuthenticationErrorPresentation.signInMessage(
                statusCode: 403,
                errorCode: "PRODUCT_ACCESS_REQUIRED"
            ),
            "Private Beta access is required. Enter a Product Access Code to continue."
        )
        XCTAssertEqual(
            AuthenticationErrorPresentation.signInMessage(
                statusCode: 403,
                errorCode: "FORBIDDEN"
            ),
            "This account is disabled. Please contact support."
        )
        XCTAssertEqual(
            AuthenticationErrorPresentation.signInMessage(
                statusCode: 404,
                errorCode: nil
            ),
            "Email or password is incorrect."
        )
        XCTAssertEqual(
            AuthenticationErrorPresentation.signInMessage(
                statusCode: 429,
                errorCode: "RATE_LIMIT_EXCEEDED"
            ),
            "Too many sign-in attempts. Please wait a moment and try again."
        )
        XCTAssertEqual(
            AuthenticationErrorPresentation.signInMessage(
                statusCode: 503,
                errorCode: "SERVICE_UNAVAILABLE"
            ),
            "Sign-in is temporarily unavailable. Please try again later."
        )
    }

    func testFederatedSignupForAPendingAccountCanFindRecovery() {
        XCTAssertEqual(
            AuthenticationErrorPresentation.registrationMessage(statusCode: 403, errorCode: "ACCOUNT_DELETION_PENDING"),
            "Account deletion requested. Go to Sign in and choose Check deletion status."
        )
    }

    func testRegistrationPresentationExplainsPrivateBetaRequirement() {
        XCTAssertEqual(
            AuthenticationErrorPresentation.registrationMessage(
                statusCode: 403,
                errorCode: "PRODUCT_ACCESS_REQUIRED"
            ),
            "Private Beta access is required. Enter a Product Access Code to continue."
        )
    }

    func testRegistrationOnlyOffersCodeRecoveryForTheCodeRejection() {
        XCTAssertTrue(
            AuthenticationErrorPresentation.registrationRejectsCode(statusCode: 422, errorCode: nil)
        )
        XCTAssertFalse(
            AuthenticationErrorPresentation.registrationRejectsCode(
                statusCode: 422, errorCode: "PRODUCT_ACCESS_REQUIRED"
            )
        )
        XCTAssertFalse(
            AuthenticationErrorPresentation.registrationRejectsCode(
                statusCode: 422, errorCode: "RATE_LIMIT_EXCEEDED"
            )
        )
    }

    func testVerificationCodePresentationDoesNotExposeServerText() {
        XCTAssertEqual(
            AuthenticationErrorPresentation.verificationCodeMessage(
                statusCode: 400,
                errorCode: "VALIDATION_ERROR"
            ),
            "Please enter a valid email address."
        )
        XCTAssertEqual(
            AuthenticationErrorPresentation.verificationCodeMessage(
                statusCode: 429,
                errorCode: "RATE_LIMIT_EXCEEDED"
            ),
            "Too many verification code requests. Please wait a moment and try again."
        )
        XCTAssertEqual(
            AuthenticationErrorPresentation.verificationCodeMessage(
                statusCode: 503,
                errorCode: "SERVICE_UNAVAILABLE"
            ),
            "Verification code service is temporarily unavailable. Please try again later."
        )
    }
}
