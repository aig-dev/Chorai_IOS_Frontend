import CoreFlow
import Foundation
import XCTest

final class RegistrationDraftTests: XCTestCase {
    func testUsernameCannotContainANulAndVerificationCodeHasExactlySixScalars() {
        var draft = RegistrationDraft(
            email: "one@example.com", code: "123456", username: "A\u{0}B",
            password: "Ab123456", confirmPassword: "Ab123456"
        )
        XCTAssertFalse(draft.canContinue(.username))
        XCTAssertFalse(draft.canRegister)
        draft.username = "AB"
        draft.code = "e\u{301}12345"
        XCTAssertFalse(draft.canContinue(.code))
        draft.code = "123456"
        XCTAssertTrue(draft.canRegister)
    }

    func testConfirmationMustMatchTheSubmittedPasswordBytes() {
        var draft = RegistrationDraft(
            email: "one@example.com", code: "123456", username: "Chora",
            password: "Ab1testé", confirmPassword: "Ab1teste\u{301}"
        )
        XCTAssertEqual(draft.password, draft.confirmPassword) // Swift canonical equivalence
        XCTAssertFalse(draft.canRegister)
        draft.confirmPassword = draft.password
        XCTAssertTrue(draft.canRegister)
    }

    func testEmailChangeInvalidatesCodeAndResendDeadlineAndIgnoresStaleSuccess() {
        let now = Date(timeIntervalSince1970: 120)
        var draft = RegistrationDraft(email: "one@example.com")
        XCTAssertTrue(draft.markCodeSent(to: draft.email, at: now))
        draft.code = "Ab12cDextra"
        XCTAssertEqual(draft.code, "Ab12cD")
        XCTAssertTrue(draft.canContinue(.code))

        draft.email = "two@example.com"
        XCTAssertEqual(draft.code, "")
        XCTAssertEqual(draft.resendSeconds(at: now), 0)
        XCTAssertFalse(draft.markCodeSent(to: "one@example.com", at: now))
        draft.code = "123456"
        XCTAssertFalse(draft.canContinue(.code))
    }

    func testResendUsesElapsedTimeAndPreservesOtherFields() {
        let now = Date(timeIntervalSince1970: 120)
        var draft = RegistrationDraft(email: "one@example.com", username: "Chora", password: "abc12345")
        XCTAssertTrue(draft.markCodeSent(to: draft.email, at: now))
        XCTAssertEqual(draft.resendSeconds(at: now.addingTimeInterval(0.5)), 60)
        XCTAssertEqual(draft.resendSeconds(at: now.addingTimeInterval(57.5)), 3)
        XCTAssertEqual(draft.resendSeconds(at: now.addingTimeInterval(70)), 0)
        XCTAssertTrue(draft.codeWasSent)
        XCTAssertEqual(draft.username, "Chora")
        XCTAssertEqual(draft.password, "abc12345")
    }

    func testCodeFormatAndConfirmationAreSeparateFromAccountSubmission() {
        var draft = RegistrationDraft(email: "one@example.com", username: "  a ", password: "abcdefgh")
        XCTAssertTrue(draft.markCodeSent(to: draft.email, at: .distantPast))
        draft.code = "Ab12Cd"
        XCTAssertTrue(draft.canContinue(.code))
        XCTAssertFalse(draft.canContinue(.username))
        XCTAssertFalse(draft.canContinue(.password))
        draft.username = "Chora"
        draft.password = "abc12345"
        draft.confirmPassword = draft.password
        XCTAssertFalse(draft.canRegister)
        draft.password = "Abc12345"
        draft.confirmPassword = "wrong"
        XCTAssertTrue(draft.canContinue(.confirm))
        XCTAssertFalse(draft.canRegister)
        draft.confirmPassword = draft.password
        XCTAssertTrue(draft.canRegister)
    }

    func testPasswordUsesTheServerAlphabetScalarMinimumAndByteMaximum() {
        for invalid in ["abc12345", "ABC12345", "Abcdefgh", "Abc1234", "Ébc12345",
                        "A中123456", "Abcdefg１", "Ab1" + String(repeating: "中", count: 24)] {
            let draft = RegistrationDraft(password: invalid)
            XCTAssertFalse(draft.canContinue(.password))
            XCTAssertNotNil(draft.passwordIssue)
        }
        for valid in ["Abc12345", "Ab1234e\u{301}", "Ab1" + String(repeating: "中", count: 23)] {
            let draft = RegistrationDraft(password: valid)
            XCTAssertTrue(draft.canContinue(.password))
            XCTAssertNil(draft.passwordIssue)
        }
    }

    func testUsernameRejectsWhitespaceAndChecksScalarBoundaries() {
        XCTAssertFalse(RegistrationDraft(username: "   ").canContinue(.username))
        XCTAssertTrue(RegistrationDraft(username: "e\u{301}").canContinue(.username))
        XCTAssertTrue(RegistrationDraft(username: String(repeating: "人", count: 50)).canContinue(.username))
        XCTAssertFalse(RegistrationDraft(username: String(repeating: "人", count: 51)).canContinue(.username))
    }

    func testCorrectingAConflictKeepsTheCodeUntilEmailChangesOrResendSucceeds() {
        var draft = RegistrationDraft(email: "one@example.com", code: "123456", username: "First",
                                      password: "GoodPass1", confirmPassword: "GoodPass1")
        draft.username = "Second"
        XCTAssertTrue(draft.canRegister)
        XCTAssertEqual(draft.code, "123456")
        XCTAssertTrue(draft.markCodeSent(to: draft.email, at: .now))
        XCTAssertFalse(draft.canRegister)
        XCTAssertEqual(draft.code, "")
        XCTAssertEqual(draft.username, "Second")
        XCTAssertEqual(draft.confirmPassword, "GoodPass1")
    }
}
