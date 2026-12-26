import CryptoKit
import Foundation

// Compiled into CoreFlow and into the extension. No account credentials, editor or network dependencies.
public enum SharedCaptureError: Error { case sessionChanged, invalidSource, empty, tooLong, unavailable }

public struct SharedCapture: Codable, Equatable, Sendable {
    public let id: UUID
    fileprivate let receivedAt: Date
    public var quote: String
    public var source: String
    public var thought: String

    public init(quote: String, source: String, thought: String) {
        id = UUID()
        receivedAt = Date()
        self.quote = quote
        self.source = source
        self.thought = thought
    }

    public static func received(text: String?, url: String?) -> Self {
        var text = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var link = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if link.isEmpty, (try? cleanURL(text)) != nil { link = text }
        if text == link { text = "" }
        return Self(quote: scrub(text), source: (try? cleanURL(link)) ?? "", thought: "")
    }

    public var plainText: String {
        [thought, quote, source].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public func validated() throws -> Self {
        var value = self
        value.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.source.isEmpty { value.source = try Self.cleanURL(value.source) }
        value.quote = Self.scrub(quote.trimmingCharacters(in: .whitespacesAndNewlines))
        value.thought = Self.scrub(thought.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !value.source.isEmpty || !value.quote.isEmpty else { throw SharedCaptureError.empty }
        guard value.plainText.unicodeScalars.count <= 10_000 else { throw SharedCaptureError.tooLong }
        return value
    }

    // The same check applies to URLs embedded in text and to links edited in the sheet.
    private static func scrub(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)https?://[^\s<>"“”]+"#) else { return "" }
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: (try? cleanURL(String(result[range]))) ?? "")
        }
        return result
    }

    private static func cleanURL(_ text: String) throws -> String {
        guard !text.contains(where: \.isWhitespace), !text.contains("\\"),
              var url = URLComponents(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, !host.contains("@") else { throw SharedCaptureError.invalidSource }
        url.user = nil
        url.password = nil
        func sensitive(_ value: String) -> Bool {
            let key = value.lowercased().filter { $0.isLetter || $0.isNumber }
            return ["token", "password", "passwd", "auth", "session", "apikey", "signature", "credential",
                    "secret", "bearer", "accesskey", "ticket", "passcode"].contains(where: key.contains)
                || ["key", "sig", "code", "jwt", "pwd", "otp", "sso"].contains(key)
        }
        if let query = url.queryItems {
            let kept = query.filter {
                !sensitive($0.name) && !($0.value ?? "").contains("://") && !($0.value ?? "").contains(";")
            }
            if kept.count != query.count { url.queryItems = kept.isEmpty ? nil : kept }
        }
        if let fragment = url.fragment, sensitive(fragment) || fragment.contains("=") || fragment.contains("@") {
            url.fragment = nil
        }
        guard let result = url.url?.absoluteString else { throw SharedCaptureError.invalidSource }
        return result
    }
}

public actor SharedCaptureInbox {
    public struct Session: Codable, Equatable, Sendable {
        fileprivate let owner: String
        fileprivate let generation: UUID
    }

    #if os(iOS)
    public static func appGroup() -> SharedCaptureInbox? {
        guard let root = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.michen.arcnote.capture"
        ) else { return nil }
        guard let build = Bundle.main.object(forInfoDictionaryKey: "ChoraiAPIEnvironment") as? String,
              ["local", "production"].contains(build) else { return nil }
        return SharedCaptureInbox(directory: root.appendingPathComponent("ShareInbox-" + build, isDirectory: true))
    }
    #endif

    private let directory: URL
    public init(directory: URL) { self.directory = directory }

    private var sessionURL: URL { directory.appendingPathComponent("active") }
    private func owner(_ actorID: String, _ environment: String) throws -> String {
        guard !actorID.isEmpty, !environment.isEmpty else { throw SharedCaptureError.sessionChanged }
        return SHA256.hash(data: try JSONEncoder().encode([actorID, environment]))
            .map { String(format: "%02x", $0) }.joined()
    }

    // The host changes the current account while the extension may be committing a share.
    // Coordinate the session check and the atomic file commit across both processes.
    private func coordinated<T>(_ work: () throws -> T) throws -> T {
        var root = directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #if os(iOS)
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try root.setResourceValues(options)
        #endif
        var result: Result<T, Error>?
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: root, options: .forMerging, error: &error) { _ in
            result = Result { try work() }
        }
        if let error { throw error }
        guard let result else { throw SharedCaptureError.unavailable }
        return try result.get()
    }

    private func write(_ value: some Encodable, to target: URL) throws {
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try JSONEncoder().encode(value).write(to: target, options: options)
    }

    private func readSession() throws -> Session? {
        guard FileManager.default.fileExists(atPath: sessionURL.path) else { return nil }
        return try JSONDecoder().decode(Session.self, from: Data(contentsOf: sessionURL))
    }

    public func current() throws -> Session? { try coordinated { try readSession() } }

    public func bind(actorID: String, environment: String) throws {
        let key = try owner(actorID, environment)
        try coordinated {
            guard (try? readSession())?.owner != key else { return }
            try write(Session(owner: key, generation: UUID()), to: sessionURL)
        }
    }

    public func unbind() throws {
        try coordinated {
            if FileManager.default.fileExists(atPath: sessionURL.path) {
                try FileManager.default.removeItem(at: sessionURL)
            }
        }
    }

    private func file(_ id: UUID, key: String) -> URL {
        directory.appendingPathComponent(key + "." + id.uuidString + ".json")
    }

    public func enqueue(_ capture: SharedCapture, for session: Session) throws {
        let clean = try capture.validated()
        try coordinated {
            guard try readSession() == session else { throw SharedCaptureError.sessionChanged }
            let target = file(clean.id, key: session.owner)
            if !FileManager.default.fileExists(atPath: target.path) { try write(clean, to: target) }
        }
    }

    public func pending(actorID: String, environment: String) throws -> [SharedCapture] {
        let key = try owner(actorID, environment)
        return try coordinated {
            guard try readSession()?.owner == key else { throw SharedCaptureError.sessionChanged }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return files.filter { $0.lastPathComponent.hasPrefix(key + ".") && $0.pathExtension == "json" }
                .compactMap { url -> SharedCapture? in
                    // Keep an unreadable entry on disk without blocking the rest of the inbox.
                    guard let data = try? Data(contentsOf: url),
                          let capture = try? JSONDecoder().decode(SharedCapture.self, from: data).validated(),
                          file(capture.id, key: key).lastPathComponent == url.lastPathComponent else { return nil }
                    return capture
                }.sorted { $0.receivedAt < $1.receivedAt }
        }
    }

    public func acknowledge(_ id: UUID, actorID: String, environment: String) throws {
        let key = try owner(actorID, environment)
        try coordinated {
            guard try readSession()?.owner == key else { throw SharedCaptureError.sessionChanged }
            let url = file(id, key: key)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
