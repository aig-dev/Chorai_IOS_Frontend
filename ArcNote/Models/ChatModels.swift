import Foundation
import UIKit
import Combine
import CoreFlow

@MainActor
protocol ChatConversationFetching {
    func getConversations() -> AnyPublisher<ConversationsResponse, NetworkError>
}

struct ChatClearCommand: Codable, Sendable, Equatable {
    let conversationID: String
    let throughMessageID: String
    let requestID: UUID
}

struct ChatClearReceipt: Codable, Sendable {
    let conversation_id: String
    let through_message_id: String
    let request_id: UUID
    let cleared_at: String

    func confirms(_ command: ChatClearCommand) -> Bool {
        conversation_id == command.conversationID && through_message_id == command.throughMessageID
            && request_id == command.requestID && ChatTimestamp.parse(cleared_at) != nil
    }
}

@MainActor
protocol ChatDetailFetching {
    func chatSourceCards(_ ids: [String], actorID: String) async throws -> [ChatSourceCard]
    func saveChatNote(conversation: String, message: String, actorID: String) async throws -> String
    func verifyChatNote(_ id: String, actorID: String) async throws
    func clearHistory(_ command: ChatClearCommand) async throws -> ChatClearReceipt
    func getConversationDetail(
        conversationId: String
    ) -> AnyPublisher<ChatDetailResponse, NetworkError>
    func getMessages(
        conversationId: String,
        page: Int,
        perPage: Int
    ) -> AnyPublisher<MessagesListResponse, NetworkError>
    func sendMessage(
        conversationId: String,
        request: SendMessageRequest
    ) -> AnyPublisher<SendMessageResponse, NetworkError>
    func retryAgentReply(
        conversationId: String,
        sourceMessageId: String
    ) -> AnyPublisher<AgentReplyRetryResponse, NetworkError>
    func streamConversationEvents(
        conversationId: String,
        lastEventID: String?
    ) -> AnyPublisher<ChatConversationEvent, NetworkError>
    func getReferencedNote(
        cardId: String
    ) -> AnyPublisher<NoteCard, NetworkError>
}

extension ChatDetailFetching {
    func clearHistory(_ command: ChatClearCommand) async throws -> ChatClearReceipt {
        throw NetworkError.unauthorized
    }
}

extension NetworkManager: ChatConversationFetching, ChatDetailFetching {
    func getReferencedNote(
        cardId: String
    ) -> AnyPublisher<NoteCard, NetworkError> {
        CardDetailReader.shared.referencedNote(cardID: cardId)
    }
}

@MainActor
final class ChatHistoryVisibilityDependency: ObservableObject {
    let visibility: ChatHistoryVisibility
    @Published private(set) var revision = 0
    let accountClears = PassthroughSubject<(actorID: String, conversationID: String), Never>()

    init(visibility: ChatHistoryVisibility = ChatHistoryVisibility()) {
        self.visibility = visibility
    }

    func clear(actorID: String, at date: Date) {
        visibility.clear(actorID: actorID, at: date)
        revision &+= 1
    }

    func isVisible(timestampString: String?, actorID: String) -> Bool {
        visibility.isVisible(timestampString: timestampString, actorID: actorID)
    }
}

// MARK: 对话伙伴模型
struct ChatPartner: Codable {
    let id: String
    let username: String?
    let avatarUrl: String?
    
    enum CodingKeys: String, CodingKey {
        case id = "actor_id"
        case username
        case avatarUrl = "avatar_url"
    }

    init(id: String, username: String?, avatarUrl: String?) {
        self.id = id
        self.username = username
        self.avatarUrl = avatarUrl
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        avatarUrl = try container.decodeIfPresent(String.self, forKey: .avatarUrl)
    }
}

// MARK: 最后消息模型
struct LastMessage: Codable {
    let content: String
    let createdAt: String
    let senderId: String
    
    enum CodingKeys: String, CodingKey {
        case content
        case createdAt = "created_at"
        case senderId = "sender_actor_id"
    }
}

// MARK: 对话模型
struct Conversation: Codable, Identifiable {
    let id: String
    let partner: ChatPartner
    let lastMessage: LastMessage?
    let unreadCount: Int
    let createdAt: String
    
    enum CodingKeys: String, CodingKey {
        case id = "conversation_id"
        case partner = "participant"
        case lastMessage = "last_message"
        case unreadCount = "unread_count"
        case createdAt = "created_at"
    }
}

// MARK: 分页信息模型
struct ChatPagination: Codable {
    let page: Int
    let perPage: Int
    let total: Int
    let pages: Int
    let hasNext: Bool
    let hasPrev: Bool
    
    enum CodingKeys: String, CodingKey {
        case page, total, pages
        case perPage = "per_page"
        case hasNext = "has_next"
        case hasPrev = "has_prev"
    }
}

// MARK: 对话列表响应模型
struct ConversationsResponse: Codable {
    let success: Bool
    let data: ConversationsData

    var conversations: [Conversation] { data.items }
    var pagination: ChatPagination { data.pagination }
}

struct ConversationsData: Codable {
    let items: [Conversation]
    let pagination: ChatPagination
}

// MARK: 聊天详情响应模型
struct ChatDetailResponse: Codable {
    let success: Bool
    let data: ChatDetailConversation

    var conversation: ChatDetailConversation { data }
}

struct ChatDetailConversation: Codable {
    let id: String
    let partner: ChatPartner
    let createdAt: String
    let lastMessageTime: String?
    var participantType: String? = nil
    
    enum CodingKeys: String, CodingKey {
        case id = "conversation_id"
        case partner = "participant"
        case createdAt = "created_at"
        case lastMessageTime = "last_message_at"
        case participantType = "participant_type"
    }
}

// MARK: 消息列表响应模型
struct MessagesListResponse: Codable {
    let success: Bool
    let data: MessagesListData

    var messages: [APIChatMessage] { data.items }
    var pagination: ChatPagination { data.pagination }
}

struct MessagesListData: Codable {
    let items: [APIChatMessage]
    let pagination: ChatPagination
}

// MARK: 发送消息请求模型
struct SendMessageRequest: Codable {
    let content: String
    let attachedCardId: String?
    let idempotencyKey: UUID
    
    enum CodingKeys: String, CodingKey {
        case content
        case attachedCardId = "referenced_asset_id"
        case messageType = "message_type"
    }
    
    init(content: String, attachedCardId: String? = nil, idempotencyKey: UUID = UUID()) {
        self.content = content
        self.attachedCardId = attachedCardId
        self.idempotencyKey = idempotencyKey
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        content = try container.decode(String.self, forKey: .content)
        attachedCardId = try container.decodeIfPresent(String.self, forKey: .attachedCardId)
        idempotencyKey = UUID()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(content, forKey: .content)
        try container.encode("text", forKey: .messageType)
        if let attachedCardId {
            try container.encode(attachedCardId, forKey: .attachedCardId)
        }
    }
}

// MARK: 发送消息响应模型
struct SendMessageResponse: Codable {
    let success: Bool
    let data: SendMessageData

    var message: APIChatMessage { data.message }
}

struct SendMessageData: Codable {
    let message: APIChatMessage
    let eventId: UInt64?

    enum CodingKeys: String, CodingKey {
        case message
        case eventId = "event_id"
    }

    init(message: APIChatMessage, eventId: UInt64? = nil) {
        self.message = message
        self.eventId = eventId
    }
}

struct AgentReplyRetryResponse: Codable {
    let success: Bool
    let data: AgentReplyRetryData
}

struct AgentReplyRetryData: Codable {
    let status: String
    let sourceMessageId: String

    enum CodingKeys: String, CodingKey {
        case status
        case sourceMessageId = "source_message_id"
    }
}

// MARK: 聊天消息模型
struct APIChatMessage: Codable, Identifiable {
    let id: String
    let content: String
    let senderId: String
    let receiverId: String
    let createdAt: String
    let messageType: String
    var referencedAssetId: String?
    var isFromCurrentUser: Bool
    var attachedCards: [NoteCard]
    let conversationID: String?
    let idempotencyKey: String?
    let sourceType: String?
    var agentMeta: ChatNoteEvidence?
    var savedNoteID: String?
    
    enum CodingKeys: String, CodingKey {
        case id = "message_id"
        case content
        case senderId = "sender_actor_id"
        case receiverId = "receiver_actor_id"
        case createdAt = "created_at"
        case messageType = "message_type"
        case referencedAssetId = "referenced_asset_id"
        case conversationID = "conversation_id"
        case idempotencyKey = "idempotency_key"
        case sourceType = "source_type"
        case agentMeta = "agent_meta"
        case savedNoteID = "saved_note_id"
    }
    
    // 普通初始化方法
    init(id: String, content: String, senderId: String, receiverId: String, createdAt: String, messageType: String, referencedAssetId: String? = nil, isFromCurrentUser: Bool, attachedCards: [NoteCard] = [], conversationID: String? = nil, idempotencyKey: String? = nil, sourceType: String? = nil) {
        self.id = id
        self.content = content
        self.senderId = senderId
        self.receiverId = receiverId
        self.createdAt = createdAt
        self.messageType = messageType
        self.referencedAssetId = referencedAssetId
        self.isFromCurrentUser = isFromCurrentUser
        self.attachedCards = attachedCards
        self.conversationID = conversationID
        self.idempotencyKey = idempotencyKey
        self.sourceType = sourceType
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        content = try container.decode(String.self, forKey: .content)
        senderId = try container.decode(String.self, forKey: .senderId)
        receiverId = try container.decode(String.self, forKey: .receiverId)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        messageType = try container.decode(String.self, forKey: .messageType)
        referencedAssetId = try container.decodeIfPresent(String.self, forKey: .referencedAssetId)
        conversationID = try container.decodeIfPresent(String.self, forKey: .conversationID)
        idempotencyKey = try container.decodeIfPresent(String.self, forKey: .idempotencyKey)
        sourceType = try container.decodeIfPresent(String.self, forKey: .sourceType)
        agentMeta = try? container.decodeIfPresent(ChatNoteEvidence.self, forKey: .agentMeta)
        savedNoteID = try? container.decodeIfPresent(String.self, forKey: .savedNoteID)
        
        // 这里需要根据当前用户ID来判断，暂时设为false，在ChatDetailManager中处理
        isFromCurrentUser = false
        attachedCards = []
    }
}

// MARK: 聊天详情管理器
@MainActor
class ChatDetailManager: ObservableObject {
    @Published var conversation: ChatDetailConversation? {
        didSet { refreshMessagePresentation() }
    }
    @Published private(set) var displayMessages: [ChatMessage] = []
    @Published private(set) var messages: [APIChatMessage] = []
    @Published var isLoading = false
    @Published var error: String?
    @Published private(set) var agentDeliveryState: ChatAgentDeliveryState = .idle
    @Published var composerText = ""
    @Published private(set) var composerAttachments: [NoteCard] = []
    @Published private(set) var pendingSend: ChatSendAttempt?
    @Published private(set) var isSending = false
    @Published private(set) var sendError: String?
    @Published private(set) var pendingClear: ChatClearCommand?
    @Published private(set) var isClearing = false
    @Published private(set) var clearError: String?
    @Published var noteActionError: String?
    @Published private(set) var activeNoteAction: String?
    private var sourceHydration: Task<Void, Never>?
    private var sourceCards: [String: ChatSourceCard] = [:]
    private var confirmedDuringRead: [String: String] = [:]
    private var historyVersion = 0

    var requiresAIConsent: Bool {
        // Only an explicit human participant from the API can bypass the check.
        fetcher is NetworkManager && conversation?.participantType != "human"
    }

    var clearAnchor: String? {
        guard !sessionRetired, !isSending, !isLoading, !isClearing, pendingClear == nil,
              let message = messages.last, !message.id.isEmpty else { return nil }
        return message.id
    }

    var composerIsEditable: Bool {
        !sessionRetired && !isSending && (pendingSend == nil || pendingSend?.state == .rejected)
    }

    private let sendPersistence: any ChatSendAttemptPersisting
    private var sendRequestID: UUID?
    
    private let fetcher: any ChatDetailFetching
    private let humanActorID: String
    private let currentUserAvatarURL: String?
    private let participantAvatarURL: String?
    private var canonicalMessages: [APIChatMessage] = []
    private var visibleMessageDates: [Date?] = []
    private var timeChangeCancellable: AnyCancellable?
    private let messageTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private let messageDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private weak var visibilityDependency: ChatHistoryVisibilityDependency?
    private var visibilityCancellable: AnyCancellable?
    private var avatarUpdateCancellable: AnyCancellable?
    private var eventCancellable: AnyCancellable?
    private var eventConnectionID: UUID?
    private var sessionCancellable: AnyCancellable?
    private var sessionRetired = false
    private var thinkingSourceIDs: Set<String> = []
    private var recoverySourceIDs: [String] = []
    private var unscopedDeliveryState: ChatAgentDeliveryState = .idle
    private var agentReplyRecoveryCancellable: AnyCancellable?
    private var agentReplyRecoveryRequestID: UUID?
    private var agentReplyRecoverySourceID: String?
    private var eventReconnectTask: Task<Void, Never>?
    private var eventConversationID: String?
    private var eventCursor = ChatConversationEventCursor()
    private var conversationEpoch = UUID()
    private var detailRequestID: UUID?
    private var detailCancellable: AnyCancellable?
    private var messageRequestID: UUID?
    private var messageCancellable: AnyCancellable?
    private var refreshPending = false
    private var hydrationRequestID: UUID?
    private var hydrationCancellable: AnyCancellable?
    private var cancellables = Set<AnyCancellable>()
    
    // 从AuthManager获取当前用户ID
    private var currentUserId: String? {
        humanActorID.isEmpty ? nil : humanActorID
    }

    init(
        humanActorID: String = AuthManager.shared.currentUser?.id ?? "",
        currentUserAvatarURL: String? = AuthManager.shared.userAvatar,
        participantAvatarURL: String? = nil,
        fetcher: any ChatDetailFetching = NetworkManager.shared,
        sendPersistence: (any ChatSendAttemptPersisting)? = nil
    ) {
        self.humanActorID = humanActorID
        self.currentUserAvatarURL = currentUserAvatarURL
        self.participantAvatarURL = participantAvatarURL
        self.fetcher = fetcher
        var sendPrefix = "chorai.chat-send." + APIConfiguration.baseURL
        #if DEBUG
        if let scope = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_CHAT_SEND_SCOPE"] {
            sendPrefix += "." + scope
        }
        #endif
        self.sendPersistence = sendPersistence ?? UserDefaultsChatSendAttemptStore(keyPrefix: sendPrefix)
        timeChangeCancellable = Publishers.MergeMany([
            UIApplication.significantTimeChangeNotification,
            NSLocale.currentLocaleDidChangeNotification,
            .NSSystemTimeZoneDidChange
        ].map { NotificationCenter.default.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshMessagePresentation() }
        // AuthManager publishes this notification synchronously on MainActor.
        // Retire before any queued response can reveal the prior account's data.
        sessionCancellable = NotificationCenter.default.publisher(for: .cardReadSessionDidChange)
            .sink { [weak self] _ in
                self?.sessionRetired = true
                self?.stopConversationEvents()
            }
        avatarUpdateCancellable = NotificationCenter.default.publisher(
            for: ChoraAvatarUpdate.notification
        )
        .compactMap(ChoraAvatarUpdate.init(notification:))
        .receive(on: DispatchQueue.main)
        .sink { [weak self] update in
            self?.applyAvatarUpdate(update)
        }
    }

    func bindVisibility(_ dependency: ChatHistoryVisibilityDependency) {
        guard visibilityDependency !== dependency else { return }
        visibilityDependency = dependency
        visibilityCancellable = dependency.$revision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.publishVisibleMessages() }
    }
    
    func loadConversationDetail(conversationId: String) {
        guard !sessionRetired else { return }
        startConversationEvents(conversationId: conversationId)
        detailCancellable?.cancel()
        let epoch = conversationEpoch
        let requestID = UUID()
        detailRequestID = requestID
        error = nil
        loadMessages(conversationId: conversationId)
        detailCancellable = fetcher.getConversationDetail(conversationId: conversationId)
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { [weak self] completion in
                    guard let self, self.conversationEpoch == epoch,
                          self.detailRequestID == requestID else { return }
                    self.detailRequestID = nil
                    self.detailCancellable = nil
                    self.updateLoadingState()
                    if case .failure(let error) = completion {
                        self.error = error.localizedDescription
                    }
                },
                receiveValue: { [weak self] response in
                    guard let self, self.conversationEpoch == epoch,
                          self.detailRequestID == requestID else { return }
                    self.conversation = response.conversation
                }
            )
    }

    func startConversationEvents(conversationId: String) {
        guard !sessionRetired else { return }
        guard eventConversationID != conversationId else {
            if eventCancellable == nil {
                connectConversationEvents(conversationId: conversationId)
            }
            return
        }

        stopConversationEvents()
        eventConversationID = conversationId
        pendingClear = savedClear(conversationId)
        restorePendingSend(conversationID: conversationId)
        connectConversationEvents(conversationId: conversationId)
    }

    func stopConversationEvents() {
        // Invalidate identities before canceling: cancellation may synchronously
        // call a transport, and an already enqueued callback may still arrive.
        conversationEpoch = UUID()
        retireNoteActions()
        isClearing = false
        pendingClear = nil
        clearError = nil
        sendRequestID = nil
        isSending = false
        pendingSend = nil
        composerText = ""
        composerAttachments = []
        sendError = nil
        eventConnectionID = nil
        detailRequestID = nil
        messageRequestID = nil
        hydrationRequestID = nil
        refreshPending = false
        detailCancellable?.cancel()
        detailCancellable = nil
        messageCancellable?.cancel()
        messageCancellable = nil
        hydrationCancellable?.cancel()
        hydrationCancellable = nil
        cancellables.removeAll()
        canonicalMessages = []
        visibleMessageDates = []
        messages = []
        displayMessages = []
        conversation = nil
        error = nil
        updateLoadingState()
        eventConversationID = nil
        eventCursor = ChatConversationEventCursor()
        eventReconnectTask?.cancel()
        eventReconnectTask = nil
        eventCancellable?.cancel()
        eventCancellable = nil
        agentReplyRecoveryCancellable?.cancel()
        agentReplyRecoveryCancellable = nil
        agentReplyRecoveryRequestID = nil
        agentReplyRecoverySourceID = nil
        thinkingSourceIDs.removeAll()
        recoverySourceIDs.removeAll()
        unscopedDeliveryState = .idle
        agentDeliveryState = .idle
    }
    
    private func clearKey(_ conversationID: String) -> String {
        "chorai.chat-clear.\(APIConfiguration.baseURL).\(humanActorID).\(conversationID)"
    }

    private func savedClear(_ conversationID: String) -> ChatClearCommand? {
        guard let data = UserDefaults.standard.data(forKey: clearKey(conversationID)),
              let command = try? JSONDecoder().decode(ChatClearCommand.self, from: data),
              command.conversationID == conversationID else { return nil }
        return command
    }

    func clearHistory(through anchor: String) async {
        guard !sessionRetired, !isClearing, !humanActorID.isEmpty,
              let id = eventConversationID, !anchor.isEmpty else { return }
        let command: ChatClearCommand
        if let retained = savedClear(id) {
            guard pendingClear == retained, retained.throughMessageID == anchor else {
                pendingClear = retained
                return
            }
            command = retained
        } else {
            if pendingClear != nil {
                // Another window already retired this command. Do not turn
                // Retry into a second clear, even when the message ID matches.
                pendingClear = nil
                clearError = nil
                loadMessages(conversationId: id)
                return
            }
            guard clearAnchor == anchor else {
                clearError = "The conversation changed. Review it before clearing."
                loadMessages(conversationId: id)
                return
            }
            command = ChatClearCommand(conversationID: id, throughMessageID: anchor, requestID: UUID())
            guard let bytes = try? JSONEncoder().encode(command) else { return }
            UserDefaults.standard.set(bytes, forKey: clearKey(id))
            pendingClear = command
        }
        clearError = nil
        isClearing = true
        let epoch = conversationEpoch
        defer { if conversationEpoch == epoch { isClearing = false } }
        do {
            let receipt = try await fetcher.clearHistory(command)
            guard epoch == conversationEpoch else { return }
            guard receipt.confirms(command) else { throw NetworkError.decodingError }
            acceptClear(receipt)
        } catch {
            guard epoch == conversationEpoch, pendingClear == command else { return }
            if (error as? NetworkError)?.cardReadStatus == 409 {
                retireClear(command)
                clearError = "The conversation changed. Review it before clearing."
                loadMessages(conversationId: id)
            } else {
                clearError = "Clear unconfirmed. Retry when connected."
            }
        }
    }

    private func retireClear(_ command: ChatClearCommand) {
        let id = command.conversationID
        if savedClear(id) == command { UserDefaults.standard.removeObject(forKey: clearKey(id)) }
        pendingClear = savedClear(id)
    }

    private func acceptClear(_ receipt: ChatClearReceipt) {
        guard let id = eventConversationID, id == receipt.conversation_id else { return }
        if let command = pendingClear, receipt.confirms(command) {
            retireClear(command)
            clearError = nil
        }
        // A page already on the main queue must not restore the old boundary.
        historyVersion &+= 1
        retireNoteActions()
        messageRequestID = nil
        messageCancellable?.cancel()
        hydrationRequestID = nil
        hydrationCancellable?.cancel()
        canonicalMessages = []
        publishVisibleMessages()
        agentReplyRecoveryRequestID = nil
        agentReplyRecoverySourceID = nil
        agentReplyRecoveryCancellable?.cancel()
        thinkingSourceIDs.removeAll()
        recoverySourceIDs.removeAll()
        unscopedDeliveryState = .idle
        agentDeliveryState = .idle
        visibilityDependency?.accountClears.send((humanActorID, id))
        loadMessages(conversationId: id)
    }

    func loadMessages(conversationId: String) {
        guard !sessionRetired else { return }
        startConversationEvents(conversationId: conversationId)
        if messageRequestID != nil {
            refreshPending = true
            return
        }

        let epoch = conversationEpoch
        let requestID = UUID()
        messageRequestID = requestID
        confirmedDuringRead.removeAll()
        sourceHydration?.cancel()
        sourceCards.removeAll()
        refreshMessagePresentation()
        refreshPending = false
        hydrationRequestID = nil
        hydrationCancellable?.cancel()
        hydrationCancellable = nil
        error = nil
        updateLoadingState()

        messageCancellable = fetcher.getMessages(
            conversationId: conversationId,
            page: 1,
            perPage: 20
        )
            .flatMap { [fetcher] firstPage -> AnyPublisher<MessagesListResponse, NetworkError> in
                let latestPage = max(1, firstPage.pagination.pages)
                guard latestPage > 1 else {
                    return Just(firstPage)
                        .setFailureType(to: NetworkError.self)
                        .eraseToAnyPublisher()
                }
                return fetcher.getMessages(
                    conversationId: conversationId,
                    page: latestPage,
                    perPage: firstPage.pagination.perPage
                )
                .flatMap { response -> AnyPublisher<MessagesListResponse, NetworkError> in
                    let current = response.pagination.pages
                    // Another device may clear between page 1 and our last-page read.
                    if current > 0, current < latestPage, response.messages.isEmpty {
                        return fetcher.getMessages(conversationId: conversationId, page: current,
                                                   perPage: firstPage.pagination.perPage)
                    }
                    return Just(response).setFailureType(to: NetworkError.self).eraseToAnyPublisher()
                }
                .eraseToAnyPublisher()
            }
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { [weak self] completion in
                    guard let self, self.conversationEpoch == epoch,
                          self.messageRequestID == requestID else { return }
                    self.messageRequestID = nil
                    self.messageCancellable = nil
                    if self.refreshPending {
                        self.loadMessages(conversationId: conversationId)
                    } else {
                        self.updateLoadingState()
                        if case .failure(let error) = completion {
                            self.error = error.localizedDescription
                        }
                    }
                },
                receiveValue: { [weak self] response in
                    guard let self, self.conversationEpoch == epoch,
                          self.messageRequestID == requestID,
                          !self.refreshPending else { return }
                    guard response.success else { return }
                    self.canonicalMessages = response.messages.map { message in
                        var item = message
                        if let saved = self.confirmedDuringRead[message.id] { item.savedNoteID = saved }
                        return item
                    }
                    self.publishVisibleMessages()
                    self.hydrateChatSources(conversation: conversationId)
                    self.hydrateReferencedNotes()
                }
            )
    }

    private func updateLoadingState() {
        isLoading = detailRequestID != nil || messageRequestID != nil
    }

    func updateMessageOwnership() {
        guard let userId = currentUserId else {
            print("无法获取当前用户ID")
            return
        }
        canonicalMessages = canonicalMessages.map { message in
            var updatedMessage = message
            updatedMessage.isFromCurrentUser = (message.senderId == userId)
            return updatedMessage
        }
        publishVisibleMessages()
    }
    
    func updateComposerAttachments(_ notes: [NoteCard]) {
        guard eventConversationID != nil, composerIsEditable else { return }
        composerAttachments = notes
    }

    func removeComposerAttachment(_ note: NoteCard) {
        guard composerIsEditable else { return }
        composerAttachments.removeAll { $0.id == note.id }
    }

    private func restorePendingSend(conversationID: String) {
        do {
            pendingSend = try sendPersistence.load(actorID: humanActorID, conversationID: conversationID)
            guard let attempt = pendingSend else { return }
            composerText = attempt.content
            if let reference = attempt.referencedAssetID {
                // No private preview is persisted. Hydration still needs current authorization.
                composerAttachments = [NoteCard(id: reference, title: "Attached note", description: "Attached note", isPublic: false, username: "", avatarUrl: nil)]
                let epoch = conversationEpoch
                fetcher.getReferencedNote(cardId: reference)
                    .receive(on: DispatchQueue.main)
                    .sink(receiveCompletion: { _ in }, receiveValue: { [weak self] note in
                        guard let self, self.conversationEpoch == epoch,
                              self.pendingSend?.requestID == attempt.requestID,
                              self.composerAttachments.map(\.id) == [reference] else { return }
                        self.composerAttachments = [note]
                    }).store(in: &cancellables)
            }
            sendError = attempt.state == .rejected
                ? "Your message wasn't sent. Your draft is saved."
                : "Your message hasn't been confirmed. Retry to recover it."
        } catch {
            sendError = "Couldn't restore the saved message. Reopen this conversation to try again."
        }
    }

    func retryPendingSend(conversationId: String) {
        guard let attempt = pendingSend, attempt.state != .rejected else { return }
        sendMessage(conversationId: conversationId, content: attempt.content, attachedNotes: composerAttachments)
    }

    func sendMessage(conversationId: String, content: String, attachedNotes: [NoteCard]) {
        guard !sessionRetired, eventConversationID == conversationId, !isSending else { return }
        guard attachedNotes.count <= 1 else {
            sendError = "Attach one note per message. Your draft is unchanged."
            return
        }
        let attempt: ChatSendAttempt
        do {
            var saved = try sendPersistence.load(actorID: humanActorID, conversationID: conversationId)
            if let retained = pendingSend, retained.state != .rejected {
                guard retained.conversationID == conversationId,
                      retained.content == content,
                      retained.referencedAssetID == attachedNotes.first?.id else {
                    sendError = "Recover your earlier message before sending another."
                    return
                }
                if saved == nil {
                    // Another view may have acknowledged and removed this record.
                    // Reconstruct the original identity so a late failure can only
                    // replay that send, never create a second message.
                    let restored = ChatSendAttempt(actorID: retained.actorID,
                        conversationID: retained.conversationID, requestID: retained.requestID,
                        content: retained.content, referencedAssetID: retained.referencedAssetID)
                    try sendPersistence.save(restored, replacing: nil)
                    saved = restored
                }
                guard saved?.isSameSend(as: retained) == true else {
                    sendError = "This conversation has a newer pending message. Reopen it to recover that message."
                    return
                }
            }
            if let saved, saved.state != .rejected {
                guard saved.content == content, saved.referencedAssetID == attachedNotes.first?.id else {
                    sendError = "Recover your earlier message before sending another."
                    return
                }
                // Every retry marks uncertainty before dispatch. A concurrent first
                // response can no longer classify the whole send as rejected.
                attempt = saved.uncertain()
                try sendPersistence.save(attempt, replacing: saved)
            } else {
                attempt = ChatSendAttempt(actorID: humanActorID, conversationID: conversationId,
                    content: content, referencedAssetID: attachedNotes.first?.id)
                try sendPersistence.save(attempt, replacing: saved)
            }
        } catch {
            sendError = "Couldn't save this message for recovery. Your draft is unchanged."
            return
        }
        pendingSend = attempt
        composerText = attempt.content
        if attempt.referencedAssetID == nil { composerAttachments = [] }
        else if composerAttachments.first?.id != attempt.referencedAssetID { composerAttachments = attachedNotes }
        sendError = nil
        isSending = true
        let epoch = conversationEpoch
        let requestID = UUID()
        sendRequestID = requestID
        let sentAtVersion = historyVersion
        let request = SendMessageRequest(content: attempt.content, attachedCardId: attempt.referencedAssetID, idempotencyKey: attempt.requestID)
        fetcher.sendMessage(conversationId: conversationId, request: request)
            .receive(on: DispatchQueue.main)
            .sink(receiveCompletion: { [weak self] completion in
                guard let self, self.conversationEpoch == epoch, self.sendRequestID == requestID else { return }
                let failure: NetworkError
                if case .failure(let error) = completion { failure = error }
                else { failure = .noData }
                self.finishUnacknowledgedSend(attempt, failure: failure)
            }, receiveValue: { [weak self] response in
                guard let self, self.conversationEpoch == epoch, self.sendRequestID == requestID else { return }
                let message = response.message
                guard response.success, !message.id.isEmpty,
                      message.conversationID == attempt.conversationID,
                      message.senderId == attempt.actorID,
                      message.idempotencyKey == attempt.requestID.uuidString.lowercased(),
                      message.messageType.uppercased() == "TEXT", message.sourceType == "HUMAN",
                      message.content == attempt.normalizedContent,
                      message.referencedAssetId == attempt.referencedAssetID else {
                    self.finishUnacknowledgedSend(attempt, failure: .decodingError)
                    return
                }
                do { try self.sendPersistence.remove(attempt) }
                catch {
                    self.finishUnacknowledgedSend(attempt, failure: .unknown)
                    return
                }
                self.sendRequestID = nil
                self.isSending = false
                self.pendingSend = nil
                self.sendError = nil
                let visibleAttachments = self.composerAttachments
                if self.composerText == attempt.content {
                    self.composerText = ""
                    self.composerAttachments = []
                }
                if self.eventCancellable == nil { self.connectConversationEvents(conversationId: conversationId) }
                // An old replay acknowledges delivery, not current visibility.
                guard self.historyVersion == sentAtVersion, attempt.state == .awaitingFirstReceipt else {
                    self.loadMessages(conversationId: conversationId)
                    return
                }
                var accepted = message
                accepted.attachedCards = visibleAttachments.filter { $0.id == attempt.referencedAssetID }
                self.canonicalMessages.removeAll { $0.id == accepted.id }
                self.canonicalMessages.append(accepted)
                self.publishVisibleMessages()
                self.loadMessages(conversationId: conversationId)
            }).store(in: &cancellables)
    }

    private func finishUnacknowledgedSend(_ attempt: ChatSendAttempt, failure: NetworkError) {
        let rejected = attempt.state == .awaitingFirstReceipt
            && failure.cardReadStatus.map { [400, 401, 403, 404, 409, 413, 422].contains($0) } == true
        do {
            try sendPersistence.save(rejected ? attempt.rejected() : attempt.uncertain(), replacing: attempt)
        } catch {
            // A different view may already have retried or settled this identity.
            // Never overwrite its record with this callback's older state.
        }
        let current = try? sendPersistence.load(actorID: humanActorID, conversationID: attempt.conversationID)
        pendingSend = current?.isSameSend(as: attempt) == true ? current : attempt.uncertain()
        sendRequestID = nil
        isSending = false
        sendError = pendingSend?.state == .rejected
            ? "Your message wasn't sent. Edit your draft or try again."
            : "Your message hasn't been confirmed. Retry to recover it."
    }

    func retryAgentReply(conversationId: String, sourceMessageId: String) {
        let sourceMessageID = sourceMessageId.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !sourceMessageID.isEmpty,
              eventConversationID == conversationId else { return }

        agentReplyRecoveryCancellable?.cancel()
        let requestID = UUID()
        agentReplyRecoveryRequestID = requestID
        agentReplyRecoverySourceID = sourceMessageID
        applyDeliveryUpdate(ChatAgentDeliveryUpdate(state: .thinking, shouldRefreshMessages: false, sourceMessageIDs: [sourceMessageID]))

        agentReplyRecoveryCancellable = fetcher.retryAgentReply(
            conversationId: conversationId,
            sourceMessageId: sourceMessageID
        )
        .retry(2)
        .receive(on: DispatchQueue.main)
        .sink(
            receiveCompletion: { [weak self] completion in
                guard let self,
                      self.agentReplyRecoveryRequestID == requestID,
                      self.eventConversationID == conversationId else { return }
                self.agentReplyRecoveryCancellable = nil
                self.agentReplyRecoveryRequestID = nil
                self.agentReplyRecoverySourceID = nil
                if case .failure = completion {
                    self.applyDeliveryUpdate(ChatAgentDeliveryUpdate(state: .retryAvailable(sourceMessageID: sourceMessageID), shouldRefreshMessages: false))
                }
            },
            receiveValue: { [weak self] response in
                guard let self,
                      self.agentReplyRecoveryRequestID == requestID,
                      self.eventConversationID == conversationId else { return }
                let status = response.data.status.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).lowercased()
                guard response.success, response.data.sourceMessageId == sourceMessageID else {
                    self.applyDeliveryUpdate(ChatAgentDeliveryUpdate(state: .retryAvailable(sourceMessageID: sourceMessageID), shouldRefreshMessages: false))
                    return
                }
                switch status {
                case "succeeded":
                    self.applyDeliveryUpdate(ChatAgentDeliveryUpdate(state: .idle, shouldRefreshMessages: true, sourceMessageIDs: [sourceMessageID]))
                    self.loadMessages(conversationId: conversationId)
                case "accepted":
                    self.applyDeliveryUpdate(ChatAgentDeliveryUpdate(state: .thinking, shouldRefreshMessages: false, sourceMessageIDs: [sourceMessageID]))
                default:
                    self.applyDeliveryUpdate(ChatAgentDeliveryUpdate(state: .retryAvailable(sourceMessageID: sourceMessageID), shouldRefreshMessages: false))
                }
            }
        )
    }

    private func connectConversationEvents(conversationId: String) {
        guard eventConversationID == conversationId else { return }

        eventReconnectTask?.cancel()
        eventReconnectTask = nil
        let connectionID = UUID()
        eventConnectionID = connectionID
        eventCancellable?.cancel()
        eventCancellable = fetcher.streamConversationEvents(
            conversationId: conversationId,
            lastEventID: eventCursor.lastEventID
        )
        .receive(on: DispatchQueue.main)
        .sink(
            receiveCompletion: { [weak self] completion in
                guard let self,
                      self.eventConversationID == conversationId,
                      self.eventConnectionID == connectionID else { return }
                self.eventConnectionID = nil
                self.eventCancellable = nil
                if case .failure(let error) = completion {
                    switch error {
                    case .unauthorized, .forbidden, .notFound:
                        self.stopConversationEvents()
                        return
                    default:
                        break
                    }
                }
                self.scheduleEventReconnect(conversationId: conversationId)
            },
            receiveValue: { [weak self] event in
                guard let self,
                      self.eventConversationID == conversationId,
                      self.eventConnectionID == connectionID else { return }
                if let eventID = event.id?.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ), !eventID.isEmpty {
                    if let incoming = UInt64(eventID),
                       let previous = self.eventCursor.lastEventID.flatMap(UInt64.init),
                       incoming <= previous { return }
                    self.eventCursor.advance(to: eventID)
                }
                if event.name == "history.cleared",
                   let receipt = try? JSONDecoder().decode(ChatClearReceipt.self, from: event.data) {
                    self.acceptClear(receipt)
                    return
                }
                if event.name == "message.created" {
                    self.loadMessages(conversationId: conversationId)
                    return
                }
                guard let update = ChatAgentDeliveryReducer.reduce(
                    event: event
                ) else { return }

                if update.state != .thinking,
                   let recoverySource = self.agentReplyRecoverySourceID,
                   update.sourceMessageIDs.contains(recoverySource) {
                    self.agentReplyRecoveryRequestID = nil
                    self.agentReplyRecoverySourceID = nil
                    self.agentReplyRecoveryCancellable?.cancel()
                    self.agentReplyRecoveryCancellable = nil
                }
                self.applyDeliveryUpdate(update)
                if update.shouldRefreshMessages {
                    self.loadMessages(conversationId: conversationId)
                }
            }
        )
    }

    private func applyDeliveryUpdate(_ update: ChatAgentDeliveryUpdate) {
        let sources = Set(update.sourceMessageIDs)
        if sources.isEmpty {
            unscopedDeliveryState = update.state
        } else {
            unscopedDeliveryState = .idle
            switch update.state {
            case .thinking:
                thinkingSourceIDs.formUnion(sources)
                recoverySourceIDs.removeAll { sources.contains($0) }
            case .idle:
                thinkingSourceIDs.subtract(sources)
                recoverySourceIDs.removeAll { sources.contains($0) }
            case .retryAvailable(let sourceMessageID):
                thinkingSourceIDs.subtract(sources)
                recoverySourceIDs.removeAll { sources.contains($0) || $0 == sourceMessageID }
                recoverySourceIDs.append(sourceMessageID)
            }
        }
        if !thinkingSourceIDs.isEmpty || unscopedDeliveryState == .thinking {
            agentDeliveryState = .thinking
        } else if let source = recoverySourceIDs.last {
            agentDeliveryState = .retryAvailable(sourceMessageID: source)
        } else {
            agentDeliveryState = unscopedDeliveryState
        }
    }

    private func scheduleEventReconnect(conversationId: String) {
        eventReconnectTask?.cancel()
        eventReconnectTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.connectConversationEvents(conversationId: conversationId)
        }
    }
    
    private func refreshMessagePresentation() {
        guard let userId = currentUserId else {
            displayMessages = []
            return
        }
        let calendar = Calendar.current
        let now = Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        messageTimeFormatter.timeZone = calendar.timeZone
        messageDayFormatter.timeZone = calendar.timeZone
        // Parse once when message inputs change, and use source order to break
        // timestamp ties. View updates only read the prepared values.
        displayMessages = messages.enumerated().sorted { lhs, rhs in
            let left = visibleMessageDates[lhs.offset] ?? .distantPast
            let right = visibleMessageDates[rhs.offset] ?? .distantPast
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map { index, message in
            let timestamp: String
            if let date = visibleMessageDates[index] {
                if calendar.isDate(date, inSameDayAs: now) {
                    timestamp = messageTimeFormatter.string(from: date)
                } else if let yesterday, calendar.isDate(date, inSameDayAs: yesterday) {
                    timestamp = "Yesterday \(messageTimeFormatter.string(from: date))"
                } else {
                    timestamp = messageDayFormatter.string(from: date)
                }
            } else {
                timestamp = "Unknown"
            }
            let isFromMe = message.senderId == userId
            return ChatMessage(
                id: message.id,
                content: message.content,
                isFromMe: isFromMe,
                timestamp: timestamp,
                avatarURL: isFromMe
                    ? currentUserAvatarURL
                    : (conversation?.partner.avatarUrl ?? participantAvatarURL),
                attachedNotes: message.attachedCards.isEmpty ? nil : message.attachedCards,
                noteAction: message.noteAction(viewer: userId, conversation: eventConversationID ?? ""),
                sources: message.sources(viewer: userId, conversation: eventConversationID ?? "").map { ref in
                    let current = sourceCards[ref.asset_id]
                    let text = current?.preview(for: userId)
                    return ChatNoteSource(id: ref.asset_id, preview: text,
                                          changed: text != nil && current?.current_version_id != ref.version_id)
                }
            )
        }
    }

    private func applyAvatarUpdate(_ update: ChoraAvatarUpdate) {
        guard let conversation,
              conversation.partner.id == update.actorID else {
            return
        }
        self.conversation = ChatDetailConversation(
            id: conversation.id,
            partner: ChatPartner(
                id: conversation.partner.id,
                username: conversation.partner.username,
                avatarUrl: update.avatarURL
            ),
            createdAt: conversation.createdAt,
            lastMessageTime: conversation.lastMessageTime,
            participantType: conversation.participantType
        )
    }

    private func publishVisibleMessages() {
        let dated = canonicalMessages.map { (message: $0, date: ChatTimestamp.parse($0.createdAt)) }
        let visible = dated.filter {
            visibilityDependency?.visibility.isVisible(timestamp: $0.date, actorID: humanActorID) ?? true
        }
        visibleMessageDates = visible.map(\.date)
        messages = visible.map(\.message)
        refreshMessagePresentation()
    }

    private func retireNoteActions() {
        sourceHydration?.cancel()
        sourceHydration = nil
        sourceCards.removeAll()
        confirmedDuringRead.removeAll()
        activeNoteAction = nil
        noteActionError = nil
    }

    private func hydrateChatSources(conversation: String) {
        let ids = Set(messages.flatMap { $0.sources(viewer: humanActorID, conversation: conversation).map(\.asset_id) })
        guard !ids.isEmpty else { return }
        let epoch = conversationEpoch
        sourceHydration = Task { [weak self, fetcher, humanActorID] in
            guard let cards = try? await fetcher.chatSourceCards(ids.sorted(), actorID: humanActorID),
                  !Task.isCancelled, let self, self.conversationEpoch == epoch else { return }
            self.sourceCards = Dictionary(cards.compactMap { card in
                guard ids.contains(card.asset_id), card.preview(for: humanActorID) != nil else { return nil }
                return (card.asset_id, card)
            }, uniquingKeysWith: { first, _ in first })
            self.refreshMessagePresentation()
        }
    }

    func saveNote(messageID: String) async {
        guard !sessionRetired, !isClearing, activeNoteAction == nil, let conversation = eventConversationID,
              displayMessages.contains(where: { $0.id == messageID && $0.noteAction == .save }) else { return }
        let epoch = conversationEpoch, version = historyVersion
        activeNoteAction = messageID
        noteActionError = nil
        defer { if epoch == conversationEpoch && version == historyVersion { activeNoteAction = nil } }
        do {
            let id = try await fetcher.saveChatNote(conversation: conversation, message: messageID, actorID: humanActorID)
            guard epoch == conversationEpoch, version == historyVersion, ChatNoteEvidence.valid(id),
                  let index = canonicalMessages.firstIndex(where: { $0.id == messageID }) else { return }
            if messageRequestID != nil { confirmedDuringRead[messageID] = id }
            canonicalMessages[index].savedNoteID = id
            publishVisibleMessages()
        } catch {
            guard epoch == conversationEpoch, version == historyVersion else { return }
            let status = (error as? NetworkError)?.cardReadStatus
            noteActionError = [400, 401, 403, 404, 409, 410].contains(status ?? 0)
                ? "This message or its note is unavailable. Refresh to check access."
                : "Couldn’t confirm the save. Try again to check the same note."
        }
    }

    func mayOpenNote(_ id: String, messageID: String) async -> Bool {
        func linked() -> Bool {
            guard !sessionRetired, !isClearing, let message = displayMessages.first(where: { $0.id == messageID }) else { return false }
            return message.noteAction == .open(id) || message.sources.contains(where: { $0.id == id && $0.preview != nil })
        }
        guard activeNoteAction == nil, linked() else { return false }
        let epoch = conversationEpoch, version = historyVersion
        activeNoteAction = messageID
        noteActionError = nil
        defer { if epoch == conversationEpoch && version == historyVersion { activeNoteAction = nil } }
        do {
            try await fetcher.verifyChatNote(id, actorID: humanActorID)
            return epoch == conversationEpoch && version == historyVersion && linked()
        } catch {
            guard epoch == conversationEpoch, version == historyVersion else { return false }
            sourceCards.removeValue(forKey: id)
            refreshMessagePresentation()
            noteActionError = "This note is unavailable. Refresh to check access."
            return false
        }
    }

    private func hydrateReferencedNotes() {
        hydrationCancellable?.cancel()
        let epoch = conversationEpoch
        let requestID = UUID()
        hydrationRequestID = requestID
        let referencedIDs = Set(
            canonicalMessages.compactMap { message in
                message.attachedCards.isEmpty
                    ? message.referencedAssetId
                    : nil
            }
        )
        guard !referencedIDs.isEmpty else { return }

        let requests = referencedIDs.map { [fetcher] cardID in
            fetcher.getReferencedNote(cardId: cardID)
                .map { (cardID, Optional($0)) }
                .catch { _ in Just((cardID, nil)) }
                .eraseToAnyPublisher()
        }

        hydrationCancellable = Publishers.MergeMany(requests)
            .collect()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hydratedNotes in
                guard let self, self.conversationEpoch == epoch,
                      self.hydrationRequestID == requestID else { return }
                self.hydrationRequestID = nil
                self.hydrationCancellable = nil
                let notesByID = Dictionary(
                    uniqueKeysWithValues: hydratedNotes.compactMap { cardID, note in
                        note.map { (cardID, $0) }
                    }
                )
                guard !notesByID.isEmpty else { return }
                self.canonicalMessages = self.canonicalMessages.map { message in
                    guard
                        message.attachedCards.isEmpty,
                        let cardID = message.referencedAssetId,
                        let note = notesByID[cardID]
                    else {
                        return message
                    }
                    var hydrated = message
                    hydrated.attachedCards = [note]
                    return hydrated
                }
                self.publishVisibleMessages()
            }
    }
    
}

enum ChatTimestamp {
    static func parse(_ value: String) -> Date? {
        CardTimestamp.parse(value)
    }
}

// MARK: 对话列表管理器
@MainActor
class ChatManager: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var isLoading = false
    @Published var error: String?
    
    private let fetcher: any ChatConversationFetching
    private let humanActorID: String
    private var canonicalConversations: [Conversation] = []
    private var clearCancellable: AnyCancellable?
    private var readCancellable: AnyCancellable?
    private var readID: UUID?
    private var retired = false
    private weak var visibilityDependency: ChatHistoryVisibilityDependency?
    private var visibilityCancellable: AnyCancellable?
    private var avatarUpdateCancellable: AnyCancellable?
    private var cancellables = Set<AnyCancellable>()

    init(
        humanActorID: String = AuthManager.shared.currentUser?.id ?? "",
        fetcher: any ChatConversationFetching = NetworkManager.shared
    ) {
        self.humanActorID = humanActorID
        self.fetcher = fetcher
        NotificationCenter.default.publisher(for: .cardReadSessionDidChange)
            .sink { [weak self] _ in
                self?.retired = true
                self?.readID = nil
                self?.readCancellable?.cancel()
                self?.canonicalConversations = []
                self?.conversations = []
            }.store(in: &cancellables)
        avatarUpdateCancellable = NotificationCenter.default.publisher(
            for: ChoraAvatarUpdate.notification
        )
        .compactMap(ChoraAvatarUpdate.init(notification:))
        .receive(on: DispatchQueue.main)
        .sink { [weak self] update in
            self?.applyAvatarUpdate(update)
        }
    }

    func bindVisibility(_ dependency: ChatHistoryVisibilityDependency) {
        guard visibilityDependency !== dependency else { return }
        visibilityDependency = dependency
        visibilityCancellable = dependency.$revision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.publishVisibleConversations() }
        clearCancellable = dependency.accountClears.sink { [weak self] update in
            guard let self, self.humanActorID == update.actorID, !self.retired else { return }
            self.canonicalConversations = self.canonicalConversations.map { item in
                guard item.id == update.conversationID else { return item }
                return Conversation(id: item.id, partner: item.partner, lastMessage: nil,
                                    unreadCount: 0, createdAt: item.createdAt)
            }
            self.publishVisibleConversations()
            self.loadConversations()
        }
    }
    
    func loadConversations() {
        guard !retired else { return }
        let id = UUID()
        readID = id
        readCancellable?.cancel()
        isLoading = true
        error = nil
        
        readCancellable = fetcher.getConversations()
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { [weak self] completion in
                    guard self?.readID == id else { return }
                    self?.isLoading = false
                    if case .failure(let error) = completion {
                        self?.error = error.localizedDescription
                        print("获取对话列表失败: \(error)")
                    }
                },
                receiveValue: { [weak self] response in
                    guard self?.readID == id else { return }
                    self?.canonicalConversations = response.conversations
                    self?.publishVisibleConversations()
                    print("获取对话列表成功: \(response.conversations.count) 个对话")
                }
            )
    }
    
    func refreshConversations() {
        loadConversations()
    }

    private func publishVisibleConversations() {
        guard let visibilityDependency else {
            conversations = canonicalConversations
            return
        }
        conversations = canonicalConversations.filter {
            visibilityDependency.isVisible(
                timestampString: $0.lastMessage?.createdAt ?? $0.createdAt,
                actorID: humanActorID
            )
        }
    }

    private func applyAvatarUpdate(_ update: ChoraAvatarUpdate) {
        var didUpdate = false
        canonicalConversations = canonicalConversations.map { conversation in
            guard conversation.partner.id == update.actorID else {
                return conversation
            }
            didUpdate = true
            return Conversation(
                id: conversation.id,
                partner: ChatPartner(
                    id: conversation.partner.id,
                    username: conversation.partner.username,
                    avatarUrl: update.avatarURL
                ),
                lastMessage: conversation.lastMessage,
                unreadCount: conversation.unreadCount,
                createdAt: conversation.createdAt
            )
        }
        guard didUpdate else { return }
        publishVisibleConversations()
    }
}

// MARK: 发起会话相关模型
struct CreateConversationRequest: Codable {
    let participantId: String
    
    enum CodingKeys: String, CodingKey {
        case participantId = "participant_actor_id"
    }
}

struct CreateConversationParticipant: Codable {
    let id: String
    let username: String?
    let avatarUrl: String?
    
    enum CodingKeys: String, CodingKey {
        case id = "actor_id"
        case username
        case avatarUrl = "avatar_url"
    }
}

struct CreateConversationData: Codable {
    let id: String
    let createdAt: String
    let lastMessageTime: String?
    let participant: CreateConversationParticipant
    
    enum CodingKeys: String, CodingKey {
        case id = "conversation_id"
        case createdAt = "created_at"
        case lastMessageTime = "last_message_at"
        case participant
    }
}

struct CreateConversationResponse: Codable {
    let success: Bool
    let data: CreateConversationData

    var conversation: CreateConversationData { data }
}
