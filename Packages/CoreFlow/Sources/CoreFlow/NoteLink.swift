import Foundation

/// A reader URL is not an authorization. Detail always fetches the current card.
/// Owner receipts use a fragment and stay on the Web for the owner check.
public struct NoteLink: Sendable, Equatable {
    public let url: URL
    public let ownerOnly: Bool

    private static func valid(_ id: String) -> Bool {
        !id.hasPrefix("local-") && (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public static func destination(id: String, isPublic: Bool, isOwner: Bool, origin: URL) -> NoteLink? {
        guard valid(id), isPublic || isOwner,
              var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.host != nil, parts.scheme == "https" || parts.scheme == "http" else { return nil }
        parts.path = isPublic ? "/share/n/" + id : "/"
        if !isPublic { parts.fragment = "/note/" + id }
        return parts.url.map { NoteLink(url: $0, ownerOnly: !isPublic) }
    }

    public static func incoming(_ url: URL, origin: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == origin.host?.lowercased(),
              parts.port == nil, parts.user == nil, parts.password == nil, parts.query == nil,
              parts.fragment == nil else { return nil }
        for prefix in ["/share/n/", "/notes/"] where parts.percentEncodedPath.hasPrefix(prefix) {
            let id = String(parts.percentEncodedPath.dropFirst(prefix.count))
            return valid(id) ? id : nil
        }
        return nil
    }
}

/// A one-time, in-memory handoff. Never write account or authorization data to the URL.
public struct PendingNoteLink: Equatable, Sendable {
    private var id: String?
    private let actorID: String?
    public init(id: String, actorID: String?) { self.id = id; self.actorID = actorID }
    public mutating func take(verifiedActorID: String?) -> String? {
        guard let verifiedActorID, !verifiedActorID.isEmpty else { return nil }
        defer { id = nil }
        return actorID == nil || actorID == verifiedActorID ? id : nil
    }
}
