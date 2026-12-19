import Foundation

public struct MergeMainImageRequest: Encodable, Equatable, Sendable {
    public let baseRevision: Int
    public let baseHash: String
    public let blockId: String
    public let idemKey: String
    public let instruction: String
    public let action: String
    public let candidateId: String?

    public static func validatedInstruction(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...240).contains(text.unicodeScalars.count),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        return text
    }
}

public enum MergeMainImageResponse: Sendable {
    case preview(String, Data)
    case accepted(String, Int, String)
}

public struct MergeImageCandidate: Sendable {
    let jobID: String
    let acceptance: MergeMainImageRequest
    public let image: Data
}

public protocol CoreMergeServing: Sendable {
    var requiresAIProcessingChoice: Bool { get }
    func capabilities() async throws -> [MergeCapability]
    func createJob(_ request: MergeCreateRequest) async throws -> MergeJob
    func job(id: String) async throws -> MergeJob
    func artifact(jobID: String) async throws -> MergeArtifact
    func saveArtifact(
        jobID: String,
        request: MergeArtifactSaveRequest
    ) async throws -> MergeArtifactSaveResult
    func reviseMainImage(jobID: String, actorID: String,
                         request: MergeMainImageRequest) async throws -> MergeMainImageResponse
    func cancel(jobID: String) async throws -> MergeJob
    func commit(
        jobID: String,
        request: MergeCommitRequest
    ) async throws -> MergeCommitResult
}

public extension CoreMergeServing {
    var requiresAIProcessingChoice: Bool { false }

    func reviseMainImage(jobID: String, actorID: String,
                         request: MergeMainImageRequest) async throws -> MergeMainImageResponse {
        throw CoreMergeError.unavailable(code: "main_image_revision_unavailable")
    }

    func saveArtifact(
        jobID: String,
        request: MergeArtifactSaveRequest
    ) async throws -> MergeArtifactSaveResult {
        throw CoreMergeError.unavailable(code: "artifact_save_unavailable")
    }
}

public protocol MergeSleeping: Sendable {
    func sleep(nanoseconds: UInt64) async throws
}

public struct SystemMergeSleeper: MergeSleeping {
    public init() {}

    public func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}
