import Foundation

public struct SparkExecutionOutcome: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, CaseIterable, Sendable {
        case committedReplyUnavailable = "spark_committed_reply_unavailable"
        case committedSettlementPending = "spark_committed_settlement_pending"
        case commitUnknown = "spark_commit_unknown"
        case reservationUnknown = "spark_reservation_unknown"
        case refundPending = "spark_refund_pending"
    }
    public let reason: Reason
    public let activityID: String
    public var isCommitted: Bool {
        reason == .committedReplyUnavailable || reason == .committedSettlementPending
    }
    public init(reason: Reason, activityID: String) {
        self.reason = reason
        self.activityID = activityID
    }
    enum CodingKeys: String, CodingKey {
        case reason
        case activityID = "activity_id"
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        reason = try values.decode(Reason.self, forKey: .reason)
        activityID = try values.decode(String.self, forKey: .activityID)
        guard activityID.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil else {
            throw DecodingError.dataCorruptedError(forKey: .activityID, in: values, debugDescription: "Invalid Spark identity")
        }
    }
}

public struct APIErrorPayload: Equatable, Sendable {
    public static let sparkProcessingStoppedCode = "SPARK_PROCESSING_STOPPED"

    public let code: String?
    public let message: String?
    public let sparkOutcome: SparkExecutionOutcome?

    public init(code: String?, message: String?, sparkOutcome: SparkExecutionOutcome? = nil) {
        self.code = code
        self.message = message
        self.sparkOutcome = sparkOutcome
    }

    public static func decode(
        from data: Data,
        statusCode: Int?
    ) -> APIErrorPayload? {
        guard let envelope = try? JSONDecoder().decode(
            APIErrorEnvelope.self,
            from: data
        ) else {
            return nil
        }

        let code = firstNonEmpty(
            envelope.error?.code,
            envelope.error?.errorCode,
            envelope.code,
            envelope.errorCode
        )
        // Only the canonical failure envelope can retire an uncommitted Spark.
        // Legacy aliases, normalized strings and conflicting outcomes cannot.
        if statusCode == 403, code == sparkProcessingStoppedCode,
           envelope.success != false || envelope.error?.code != code || envelope.error?.hasContext == true {
            return nil
        }
        let message = firstNonEmpty(
            envelope.error?.message,
            envelope.message
        )
        let isHTTPFailure = statusCode.map { !(200..<300).contains($0) } ?? false
        let isErrorEnvelope = envelope.success == false || envelope.error != nil

        guard isHTTPFailure || isErrorEnvelope else {
            return nil
        }
        return APIErrorPayload(code: code, message: message, sparkOutcome: envelope.error?.sparkOutcome)
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        values.lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}

private struct APIErrorEnvelope: Decodable {
    let success: Bool?
    let error: APIErrorBody?
    let code: String?
    let errorCode: String?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case success
        case error
        case code
        case errorCode = "error_code"
        case message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        success = try? container.decode(Bool.self, forKey: .success)
        error = try? container.decode(APIErrorBody.self, forKey: .error)
        code = try? container.decode(String.self, forKey: .code)
        errorCode = try? container.decode(String.self, forKey: .errorCode)
        message = try? container.decode(String.self, forKey: .message)
    }
}

private struct APIErrorBody: Decodable {
    let code: String?
    let errorCode: String?
    let message: String?
    let sparkOutcome: SparkExecutionOutcome?
    let hasContext: Bool

    enum CodingKeys: String, CodingKey {
        case code
        case errorCode = "error_code"
        case message
        case sparkOutcome = "context"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try? container.decode(String.self, forKey: .code)
        errorCode = try? container.decode(String.self, forKey: .errorCode)
        message = try? container.decode(String.self, forKey: .message)
        hasContext = container.contains(.sparkOutcome)
        sparkOutcome = try? container.decode(SparkExecutionOutcome.self, forKey: .sparkOutcome)
    }
}

public enum AuthenticationErrorPresentation {
    public static func signInMessage(
        statusCode: Int?,
        errorCode: String?
    ) -> String {
        switch errorCode?.uppercased() {
        case "ACCOUNT_DELETION_PENDING":
            return "Account deletion requested. Check deletion status to see if you can restore your account."
        case "PRODUCT_ACCESS_REQUIRED":
            return privateBetaRequired
        case "FORBIDDEN", "ACCOUNT_DISABLED":
            return "This account is disabled. Please contact support."
        case "RATE_LIMIT_EXCEEDED":
            return "Too many sign-in attempts. Please wait a moment and try again."
        case "SERVICE_UNAVAILABLE", "DATABASE_ERROR", "INTERNAL_ERROR":
            return signInUnavailable
        case "UNAUTHORIZED", "INVALID_CREDENTIALS":
            return invalidCredentials
        default:
            switch statusCode {
            case 400, 401, 404:
                return invalidCredentials
            case 429:
                return "Too many sign-in attempts. Please wait a moment and try again."
            case let status? where (500...599).contains(status):
                return signInUnavailable
            default:
                return "Sign-in failed. Please try again."
            }
        }
    }

    private static let registrationCodeRejectionMessage =
        "Verification code is incorrect or expired. Please get a new one."

    public static func registrationRejectsCode(statusCode: Int?, errorCode: String?) -> Bool {
        registrationMessage(statusCode: statusCode, errorCode: errorCode) == registrationCodeRejectionMessage
    }

    public static func registrationMessage(
        statusCode: Int?,
        errorCode: String?
    ) -> String {
        switch errorCode?.uppercased() {
        case "ACCOUNT_DELETION_PENDING":
            return "Account deletion requested. Go to Sign in and choose Check deletion status."
        case "PRODUCT_ACCESS_REQUIRED":
            return privateBetaRequired
        case "RATE_LIMIT_EXCEEDED":
            return "Too many attempts. Please wait a moment and try again."
        case "SERVICE_UNAVAILABLE", "DATABASE_ERROR", "INTERNAL_ERROR":
            return "Registration is temporarily unavailable. Please try again later."
        case "CONFLICT":
            return "Username or email is already in use. Please try another one."
        default:
            switch statusCode {
            case 400:
                return "Invalid request parameters. Please check your input."
            case 409:
                return "Username or email is already in use. Please try another one."
            case 422:
                return registrationCodeRejectionMessage
            case 429:
                return "Too many attempts. Please wait a moment and try again."
            case let status? where (500...599).contains(status):
                return "Registration is temporarily unavailable. Please try again later."
            default:
                return "Registration failed. Please try again."
            }
        }
    }

    public static func verificationCodeMessage(
        statusCode: Int?,
        errorCode: String?
    ) -> String {
        switch errorCode?.uppercased() {
        case "VALIDATION_ERROR", "INVALID_INPUT", "BAD_REQUEST":
            return "Please enter a valid email address."
        case "RATE_LIMIT_EXCEEDED":
            return "Too many verification code requests. Please wait a moment and try again."
        case "SERVICE_UNAVAILABLE", "DATABASE_ERROR", "INTERNAL_ERROR":
            return verificationServiceUnavailable
        default:
            switch statusCode {
            case 400, 422:
                return "Please enter a valid email address."
            case 429:
                return "Too many verification code requests. Please wait a moment and try again."
            case let status? where (500...599).contains(status):
                return verificationServiceUnavailable
            default:
                return "Verification code could not be sent. Please try again."
            }
        }
    }

    private static let invalidCredentials = "Email or password is incorrect."
    private static let privateBetaRequired =
        "Private Beta access is required. Enter a Product Access Code to continue."
    private static let signInUnavailable =
        "Sign-in is temporarily unavailable. Please try again later."
    private static let verificationServiceUnavailable =
        "Verification code service is temporarily unavailable. Please try again later."
}
