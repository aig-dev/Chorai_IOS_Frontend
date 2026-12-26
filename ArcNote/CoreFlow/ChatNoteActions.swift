import CoreFlow
import Foundation

// Only typed, successful backend reads can become links. Ignore tool output and prose.
struct ChatNoteEvidence: Codable, Sendable {
    struct Source: Codable, Equatable, Sendable {
        let asset_id: String
        let version_id: String
    }
    struct Call: Codable, Sendable {
        let capability_id: String
        let status: String
        let note_sources: [Source]?
    }
    let capability_calls: [Call]?

    static func valid(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

enum ChatNoteAction: Equatable {
    case save
    case open(String)
}

struct ChatNoteSource: Identifiable, Equatable {
    let id: String
    let preview: String?
    let changed: Bool
}

struct ChatSourceCard: Codable, Sendable {
    struct Viewer: Codable, Sendable { let is_mine: Bool }
    let asset_id: String
    let schema_type: String
    let current_version_id: String
    let owner_actor_id: String
    let viewer_state: Viewer
    let title: String
    let content: String

    func preview(for actorID: String) -> String? {
        guard schema_type == "NOTE", viewer_state.is_mine, owner_actor_id == actorID,
              ChatNoteEvidence.valid(current_version_id) else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.isEmpty ? content.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        return text.isEmpty ? "Your note" : String(text.prefix(140))
    }
}

extension APIChatMessage {
    func noteAction(viewer: String, conversation: String) -> ChatNoteAction? {
        guard conversationID == conversation, ChatNoteEvidence.valid(conversation), ChatNoteEvidence.valid(id),
              !viewer.isEmpty, senderId != receiverId, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (senderId == viewer && sourceType == "HUMAN") ||
                (receiverId == viewer && (sourceType == "AGENT_REACTIVE" || sourceType == "AGENT_PROACTIVE"))
        else { return nil }
        if let savedNoteID, ChatNoteEvidence.valid(savedNoteID) { return .open(savedNoteID) }
        return .save
    }

    func sources(viewer: String, conversation: String) -> [ChatNoteEvidence.Source] {
        guard sourceType == "AGENT_REACTIVE", receiverId == viewer,
              noteAction(viewer: viewer, conversation: conversation) != nil else { return [] }
        var seen = Set<String>()
        return (agentMeta?.capability_calls ?? []).flatMap { call -> [ChatNoteEvidence.Source] in
            guard call.status == "SUCCEEDED", ["note.search", "note.get"].contains(call.capability_id) else { return [] }
            return (call.note_sources ?? []).filter {
                ChatNoteEvidence.valid($0.asset_id) && ChatNoteEvidence.valid($0.version_id) && seen.insert($0.asset_id).inserted
            }
        }
    }
}

private struct ChatSourcePage: Codable, Sendable { let items: [ChatSourceCard] }
private struct ChatSaveReceipt: Codable, Sendable { let note_id: String; let replayed: Bool }

extension NetworkManager {
    private func chatNoteAdmission(_ actorID: String) throws -> @MainActor @Sendable () -> Bool {
        guard let session = AuthManager.shared.cardReadSession, actorID == AuthManager.shared.currentUser?.id
        else { throw NetworkError.unauthorized }
        return { AuthManager.shared.cardReadSession == session && AuthManager.shared.currentUser?.id == actorID }
    }

    func chatSourceCards(_ ids: [String], actorID: String) async throws -> [ChatSourceCard] {
        let admitted = try chatNoteAdmission(actorID)
        var cards = [ChatSourceCard]()
        for offset in stride(from: 0, to: ids.count, by: 100) {
            try Task.checkCancellation()
            let requested = Array(ids[offset...].prefix(100))
            guard requested.allSatisfy(ChatNoteEvidence.valid) else { throw NetworkError.invalidURL }
            let reply = try await Self.firstValue(request(
                endpoint: APIEnvironment.assetCardsBatchPath, method: .post,
                parameters: ["asset_ids": requested],
                responseType: NetworkResponse<ChatSourcePage>.self, presentsError: false,
                suppressesPayloadLogging: true, admission: admitted
            ))
            guard admitted(), reply?.success == true, let page = reply?.data else { throw NetworkError.noData }
            cards += page.items.filter { requested.contains($0.asset_id) && $0.preview(for: actorID) != nil }
        }
        return cards
    }

    func saveChatNote(conversation: String, message: String, actorID: String) async throws -> String {
        let admitted = try chatNoteAdmission(actorID)
        guard ChatNoteEvidence.valid(conversation), ChatNoteEvidence.valid(message) else { throw NetworkError.invalidURL }
        let reply = try await Self.firstValue(request(
            endpoint: APIEnvironment.chatPrivateNotePath(conversation, message), method: .post,
            responseType: NetworkResponse<ChatSaveReceipt>.self, presentsError: false,
            suppressesPayloadLogging: true, admission: admitted
        ))
        guard admitted(), reply?.success == true, let id = reply?.data?.note_id, ChatNoteEvidence.valid(id) else {
            throw NetworkError.noData
        }
        let library = LocalNotesController.shared.library
        if library.scope == AuthManager.shared.currentNoteScope {
            Task { if admitted() { await library.synchronize() } }
        }
        return id
    }

    func verifyChatNote(_ id: String, actorID: String) async throws {
        let admitted = try chatNoteAdmission(actorID)
        guard let scope = AuthManager.shared.currentNoteScope, ChatNoteEvidence.valid(id) else { throw NetworkError.unauthorized }
        try await LocalNotesController.shared.library.refreshForOpening(assetID: id, scope: scope)
        guard admitted() else { throw NetworkError.unauthorized }
    }
}
