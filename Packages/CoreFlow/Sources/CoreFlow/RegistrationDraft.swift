import Foundation

/// Local registration details. The email code is checked only by registration.
public struct RegistrationDraft {
    public enum Step: String, Sendable {
        case email, code, username, password, confirm
    }

    public var email: String {
        didSet {
            guard oldValue != email else { return }
            code = ""
            sentEmail = nil
            resendDeadline = nil
        }
    }
    public var code: String {
        get { enteredCode }
        set { enteredCode = String(newValue.prefix(6)) }
    }
    public var username: String
    public var password: String
    public var confirmPassword: String

    private var enteredCode = ""
    private var sentEmail: String?
    private var resendDeadline: Date?

    public init(
        email: String = "",
        code: String = "",
        username: String = "",
        password: String = "",
        confirmPassword: String = ""
    ) {
        self.email = email
        self.username = username
        self.password = password
        self.confirmPassword = confirmPassword
        self.code = code
        if !code.isEmpty && !email.isEmpty {
            // A prefilled draft already has a code for this address.
            sentEmail = email
        }
    }

    public var codeWasSent: Bool { sentEmail == email }

    @discardableResult
    public mutating func markCodeSent(to address: String, at time: Date) -> Bool {
        guard address == email, canContinue(.email) else { return false }
        sentEmail = address
        code = ""
        resendDeadline = time.addingTimeInterval(60)
        return true
    }

    public func resendSeconds(at time: Date) -> Int {
        guard let resendDeadline else { return 0 }
        return max(0, Int(ceil(resendDeadline.timeIntervalSince(time))))
    }

    public var trimmedUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var usernameIssue: String? {
        if username.unicodeScalars.contains("\u{0}") { return "Remove the null character from your username." }
        return (2...50).contains(trimmedUsername.unicodeScalars.count)
            ? nil : "Choose a username with 2 to 50 characters."
    }

    // Canonically equivalent Unicode strings may have different bcrypt inputs.
    public var passwordsMatch: Bool {
        password.utf8.elementsEqual(confirmPassword.utf8)
    }

    public static let passwordRequirements =
        "Use at least 8 characters with A–Z, a–z and 0–9. Maximum 72 UTF-8 bytes."

    public var passwordIssue: String? {
        // Go counts Unicode scalars for the minimum and bcrypt counts UTF-8 bytes.
        if password.utf8.count > 72 { return "Shorten your password to 72 UTF-8 bytes or fewer." }
        let scalars = password.unicodeScalars
        if scalars.count < 8 { return "Use at least 8 characters." }
        if !scalars.contains(where: { (65...90).contains($0.value) }) { return "Add an uppercase letter (A–Z)." }
        if !scalars.contains(where: { (97...122).contains($0.value) }) { return "Add a lowercase letter (a–z)." }
        if !scalars.contains(where: { (48...57).contains($0.value) }) { return "Add a number (0–9)." }
        return nil
    }

    public func canContinue(_ step: Step) -> Bool {
        switch step {
        case .email:
            return email.range(
                of: #"\A[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\z"#,
                options: .regularExpression
            ) != nil
        case .code:
            return codeWasSent && code.count == 6 && code.unicodeScalars.count == 6
        case .username:
            return usernameIssue == nil
        case .password:
            return passwordIssue == nil
        case .confirm:
            return !confirmPassword.isEmpty
        }
    }

    public var canRegister: Bool {
        canContinue(.email) && canContinue(.code) && canContinue(.username)
            && canContinue(.password) && passwordsMatch
    }
}
