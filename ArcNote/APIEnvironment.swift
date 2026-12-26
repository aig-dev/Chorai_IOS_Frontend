import Foundation

enum APIEnvironment: String, CaseIterable {
    case local
    case production

    static let infoDictionaryKey = "ChoraiAPIEnvironment"
    static let overrideEnvironmentKey = "CHORAI_API_BASE_URL"

    static let assetCardsBatchPath = "/api/v1/assets/cards/batch"
    static func chatPrivateNotePath(_ conversation: String, _ message: String) -> String {
        "/api/chats/conversations/\(conversation)/messages/\(message)/private-note"
    }
    static let cardsPath = "/api/cards"
    static func noteCardPath(_ id: String) -> String { "/api/cards/" + id }
    static func noteBackgroundPath(_ id: String) -> String { noteCardPath(id) + "/background" }
    static let noteMediaUploadPath = "/api/v1/media/upload"
    static func mediaContentPath(_ ref: String) -> String { "/api/v1/media/" + ref + "/content" }

    static func visibilityPath(assetID: String) -> String {
        "/api/v1/assets/\(assetID)/visibility"
    }

    static let aiConsentPath = "/api/v1/ai-consent"
    static func clearChatPath(_ id: String) -> String { "/api/chats/conversations/\(id)/clear" }

    static let readAllNotificationsPath = "/api/notifications/read-all"
    static let deviceRegistrationPath = "/api/agent/devices/register"
    static func deviceRemovalPath(_ id: String) -> String? {
        guard id.hasPrefix("dtk_"), id.count == 40, UUID(uuidString: String(id.dropFirst(4))) != nil else {
            return nil
        }
        return "/api/agent/devices/" + id
    }

    static let connectedAppsPath = "/api/auth/connected-apps"

    static func changeGrantPath(_ id: String, removingNote: Bool) -> String? {
        guard UUID(uuidString: id) != nil else { return nil }
        return connectedAppsPath + "/" + id + (removingNote ? "/remove-note" : "/revoke")
    }

    static let accountDeletionPath = "/api/auth/account-deletion"

    enum AccessRoute {
        static let preflight = "/api/auth/access-code/preflight"
        static let state = "/api/v1/access"
        static let claim = "/api/v1/access/claim"
        static let campaign = "/api/v1/access/campaign"
    }

    var webOrigin: URL {
        switch self {
        case .local: return URL(string: "http://127.0.0.1:3000")!
        case .production: return baseURL
        }
    }

    var baseURL: URL {
        let rawValue: String
        switch self {
        case .local:
            rawValue = "http://127.0.0.1:8180"
        case .production:
            rawValue = "https://product.chorai.app"
        }
        guard let url = URL(string: rawValue) else {
            preconditionFailure("Invalid canonical API endpoint for \(self.rawValue)")
        }
        return url
    }

    static func normalizedBaseURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/"
        else {
            return nil
        }

        components.scheme = scheme
        components.path = ""
        return components.url
    }
}

enum APIBaseURLResolutionError: Error, Equatable, CustomStringConvertible {
    case invalidOverride
    case invalidCompiledEnvironment

    var description: String {
        switch self {
        case .invalidOverride:
            return "Invalid \(APIEnvironment.overrideEnvironmentKey) value"
        case .invalidCompiledEnvironment:
            return "Missing or invalid \(APIEnvironment.infoDictionaryKey) build setting"
        }
    }
}

struct APIBaseURLResolution: Equatable {
    let baseURL: URL
    let environmentLabel: String
}

enum APIBaseURLResolver {
    static func resolve(
        processEnvironment: [String: String],
        compiledEnvironment rawCompiledEnvironment: String?
    ) throws -> APIBaseURLResolution {
        if let rawOverride = processEnvironment[
            APIEnvironment.overrideEnvironmentKey
        ],
        !rawOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let override = APIEnvironment.normalizedBaseURL(
                from: rawOverride
            ) else {
                throw APIBaseURLResolutionError.invalidOverride
            }
            return APIBaseURLResolution(
                baseURL: override,
                environmentLabel: "override"
            )
        }

        guard let rawCompiledEnvironment,
              let environment = APIEnvironment(
                rawValue: rawCompiledEnvironment
              )
        else {
            throw APIBaseURLResolutionError.invalidCompiledEnvironment
        }
        return APIBaseURLResolution(
            baseURL: environment.baseURL,
            environmentLabel: environment.rawValue
        )
    }
}
