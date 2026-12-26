import XCTest
import Combine
import CoreFlow
@testable import ArcNote

@MainActor
final class ChatDetailManagerTests: XCTestCase {
    private func noteReply() throws -> APIChatMessage {
        let wire = #"""
        {"conversation_id":"chat","message_id":"answer","source_type":"AGENT_REACTIVE","content":"plain text ast_fake",
         "created_at":"2026-12-25T18:15:00Z","message_type":"text","sender_actor_id":"agent","receiver_actor_id":"human",
         "saved_note_id":"saved","agent_meta":{"capability_calls":[
          {"status":"FAILED","capability_id":"note.search","note_sources":[{"asset_id":"bad","version_id":"x"}]},
          {"status":"SUCCEEDED","capability_id":"note.search","note_sources":[{"asset_id":"a","version_id":"v1"},{"asset_id":"gone","version_id":"v2"}]},
          {"status":"SUCCEEDED","capability_id":"note.get","note_sources":[{"asset_id":"a","version_id":"v1"},{"asset_id":"../no","version_id":"x"}]},
          {"status":"SUCCEEDED","capability_id":"other","note_sources":[{"asset_id":"unread","version_id":"x"}]}
         ]}}
        """#
        return try JSONDecoder().decode(APIChatMessage.self, from: Data(wire.utf8))
    }

    func testHistoryRetainsThePrivateNoteAndReadReceipts() throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(noteReply())) as? [String: Any])
        XCTAssertEqual(object["saved_note_id"] as? String, "saved")
        XCTAssertNotNil(object["agent_meta"])
    }

    func testOnlyCurrentOwnerReadReceiptsAndActiveMessagesCanBeOpenedOrSaved() async throws {
        var reply = try noteReply()
        XCTAssertEqual(reply.noteAction(viewer: "human", conversation: "chat"), .open("saved"))
        XCTAssertNil(reply.noteAction(viewer: "other", conversation: "chat"))
        XCTAssertTrue(reply.sources(viewer: "other", conversation: "chat").isEmpty)
        XCTAssertTrue(reply.sources(viewer: "human", conversation: "elsewhere").isEmpty)
        XCTAssertEqual(reply.sources(viewer: "human", conversation: "chat").map(\.asset_id), ["a", "gone"])
        reply.savedNoteID = nil
        let own = APIChatMessage(id: "mine", content: "question", senderId: "human", receiverId: "agent",
            createdAt: reply.createdAt, messageType: "text", isFromCurrentUser: true, conversationID: "chat", sourceType: "HUMAN")
        let fetcher = ControlledChatFetcher()
        fetcher.sourceCards = [
            .init(asset_id: "a", schema_type: "NOTE", current_version_id: "v4", owner_actor_id: "human",
                  viewer_state: .init(is_mine: true), title: "", content: "current"),
            .init(asset_id: "gone", schema_type: "NOTE", current_version_id: "v2", owner_actor_id: "other",
                  viewer_state: .init(is_mine: true), title: "blocked", content: "private"),
        ]
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadMessages(conversationId: "chat")
        fetcher.finishPage([own, reply])
        await drainDelivery()
        await drainDelivery()
        XCTAssertEqual(manager.displayMessages.first?.noteAction, .save)
        XCTAssertEqual(manager.displayMessages.last?.sources, [
            .init(id: "a", preview: "current", changed: true), .init(id: "gone", preview: nil, changed: false)
        ])
        fetcher.permitted = ["a", "gone"]
        let allowed = await manager.mayOpenNote("a", messageID: "answer")
        let hidden = await manager.mayOpenNote("gone", messageID: "answer")
        XCTAssertTrue(allowed)
        XCTAssertFalse(hidden)
        fetcher.permitted = []
        let denied = await manager.mayOpenNote("a", messageID: "answer")
        XCTAssertFalse(denied)
        XCTAssertNil(manager.displayMessages.last?.sources.first?.preview)
        await manager.saveNote(messageID: "not-a-message")
        await manager.saveNote(messageID: "answer")
        await manager.saveNote(messageID: "answer")
        XCTAssertEqual(fetcher.saves, ["answer"])
        XCTAssertEqual(manager.displayMessages.last?.noteAction, .open("saved"))
        fetcher.saveHook = { NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil) }
        await manager.saveNote(messageID: "mine")
        XCTAssertEqual(fetcher.saves, ["answer", "mine"])
        XCTAssertTrue(manager.displayMessages.isEmpty)
        XCTAssertNil(manager.noteActionError)
    }

    func testLateFailureAfterOtherViewAcknowledgedRetriesOriginalIdentity() async throws {
        let store = makeSendStore()
        let firstFetcher = ControlledChatFetcher()
        let first = ChatDetailManager(humanActorID: "human", fetcher: firstFetcher, sendPersistence: store)
        first.startConversationEvents(conversationId: "chat")
        first.sendMessage(conversationId: "chat", content: "Original", attachedNotes: [])
        let original = try XCTUnwrap(firstFetcher.sendRequests.first)
        let secondFetcher = ControlledChatFetcher()
        let second = ChatDetailManager(humanActorID: "human", fetcher: secondFetcher, sendPersistence: store)
        second.startConversationEvents(conversationId: "chat")
        second.retryPendingSend(conversationId: "chat")
        secondFetcher.sends[0].send(SendMessageResponse(success: true, data: SendMessageData(message: acknowledgement(original))))
        await drainDelivery()
        XCTAssertNil(try store.load(actorID: "human", conversationID: "chat"))
        firstFetcher.sends[0].send(completion: .failure(.timeout))
        await drainDelivery()
        first.retryPendingSend(conversationId: "chat")
        XCTAssertEqual(firstFetcher.sendRequests.count, 2)
        XCTAssertEqual(firstFetcher.sendRequests.last?.idempotencyKey, original.idempotencyKey,
                       "A completed send in another view cannot turn a late failure into a new message")
        XCTAssertEqual(try store.load(actorID: "human", conversationID: "chat")?.state, .outcomeUnknown)
        first.stopConversationEvents()
        second.stopConversationEvents()
    }

    func testAcknowledgementPreservesGoZeroWidthSpaceBoundary() async throws {
        let store = makeSendStore()
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: store)
        manager.startConversationEvents(conversationId: "chat")
        let body = "\u{200B}Keep boundaries\u{200B}"
        manager.sendMessage(conversationId: "chat", content: body, attachedNotes: [])
        let key = try XCTUnwrap(fetcher.sendRequests.first?.idempotencyKey)
        // Go strings.TrimSpace retains U+200B. Foundation's whitespace set does not.
        let receipt = APIChatMessage(id: "accepted", content: body, senderId: "human", receiverId: "agent",
            createdAt: "2026-11-28T00:00:00Z", messageType: "TEXT", isFromCurrentUser: true,
            conversationID: "chat", idempotencyKey: key.uuidString.lowercased(), sourceType: "HUMAN")
        fetcher.sends[0].send(SendMessageResponse(success: true, data: SendMessageData(message: receipt)))
        await drainDelivery()
        XCTAssertTrue(manager.composerText.isEmpty)
        XCTAssertNil(try store.load(actorID: "human", conversationID: "chat"))
        manager.stopConversationEvents()
    }

    func testFailedSendReopensOriginalDraftAndRetriesTheSameKey() async throws {
        let store = makeSendStore()
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: store)
        manager.startConversationEvents(conversationId: "chat")
        let note = NoteCard(id: "note", title: "Note", description: "Private preview", isPublic: false, username: "", avatarUrl: nil)
        manager.composerText = "Original draft"
        manager.updateComposerAttachments([note])
        manager.sendMessage(conversationId: "chat", content: manager.composerText, attachedNotes: manager.composerAttachments)
        let original = try XCTUnwrap(fetcher.sendRequests.first)
        XCTAssertEqual(manager.composerText, "Original draft")
        fetcher.sends[0].send(completion: .failure(.timeout))
        await drainDelivery()
        XCTAssertEqual(manager.pendingSend?.state, .outcomeUnknown)
        XCTAssertEqual(manager.composerAttachments, [note])
        manager.stopConversationEvents()
        XCTAssertTrue(manager.composerText.isEmpty)

        let reopenedFetcher = ControlledChatFetcher()
        let reopened = ChatDetailManager(humanActorID: "human", fetcher: reopenedFetcher, sendPersistence: store)
        reopened.startConversationEvents(conversationId: "chat")
        XCTAssertEqual(reopened.composerText, "Original draft")
        XCTAssertEqual(reopened.composerAttachments.map(\.id), ["note"])
        XCTAssertNotEqual(reopened.composerAttachments.first?.description, "Private preview", "Private previews are reauthorized, not persisted")
        XCTAssertTrue(reopenedFetcher.sendRequests.isEmpty, "Reopening does not automatically send")
        reopened.retryPendingSend(conversationId: "chat")
        XCTAssertEqual(reopenedFetcher.sendRequests.first?.idempotencyKey, original.idempotencyKey)
        XCTAssertEqual(reopenedFetcher.sendRequests.first?.attachedCardId, original.attachedCardId)
        reopenedFetcher.sends[0].send(SendMessageResponse(success: true, data: SendMessageData(message: acknowledgement(original))))
        await drainDelivery()
        XCTAssertTrue(reopened.composerText.isEmpty)
        XCTAssertTrue(reopened.composerAttachments.isEmpty)
        XCTAssertNil(try store.load(actorID: "human", conversationID: "chat"))
        reopened.stopConversationEvents()
    }

    func testFirstDefinitiveRejectionRetainsEditableDraftAndNewSendIdentity() async throws {
        let store = makeSendStore()
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: store)
        manager.startConversationEvents(conversationId: "chat")
        manager.composerText = "Original"
        manager.sendMessage(conversationId: "chat", content: "Original", attachedNotes: [])
        fetcher.sends[0].send(completion: .failure(.forbidden))
        await drainDelivery()
        XCTAssertEqual(manager.composerText, "Original")
        XCTAssertTrue(manager.composerIsEditable)
        XCTAssertEqual(try store.load(actorID: "human", conversationID: "chat")?.state, .rejected)
        manager.composerText = "Corrected"
        manager.sendMessage(conversationId: "chat", content: "Corrected", attachedNotes: [])
        XCTAssertEqual(fetcher.sendRequests.count, 2)
        XCTAssertNotEqual(fetcher.sendRequests[0].idempotencyKey, fetcher.sendRequests[1].idempotencyKey)
        manager.stopConversationEvents()
    }

    func testRejectionAfterUnknownOutcomeCannotReleaseANewSend() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        manager.composerText = "Original"
        manager.sendMessage(conversationId: "chat", content: "Original", attachedNotes: [])
        fetcher.sends[0].send(completion: .failure(.timeout))
        await drainDelivery()
        manager.retryPendingSend(conversationId: "chat")
        fetcher.sends[1].send(completion: .failure(.forbidden))
        await drainDelivery()
        XCTAssertEqual(manager.pendingSend?.state, .outcomeUnknown)
        XCTAssertFalse(manager.composerIsEditable)
        manager.sendMessage(conversationId: "chat", content: "Different", attachedNotes: [])
        XCTAssertEqual(fetcher.sendRequests.count, 2)
        XCTAssertEqual(fetcher.sendRequests[0].idempotencyKey, fetcher.sendRequests[1].idempotencyKey)
        manager.stopConversationEvents()
    }

    func testWrongAcknowledgementCannotClearSavedDraft() async throws {
        let store = makeSendStore()
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: store)
        manager.startConversationEvents(conversationId: "chat")
        manager.composerText = "Original"
        manager.sendMessage(conversationId: "chat", content: "Original", attachedNotes: [])
        let wrong = SendMessageRequest(content: "Original")
        fetcher.sends[0].send(SendMessageResponse(success: true, data: SendMessageData(message: acknowledgement(wrong))))
        await drainDelivery()
        XCTAssertEqual(manager.composerText, "Original")
        XCTAssertTrue(manager.messages.isEmpty)
        XCTAssertEqual(try store.load(actorID: "human", conversationID: "chat")?.requestID, fetcher.sendRequests[0].idempotencyKey)
        XCTAssertEqual(manager.pendingSend?.state, .outcomeUnknown)
        manager.stopConversationEvents()
    }

    func testStorageFailurePreventsDispatchAndPreservesComposer() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: FailingChatSendPersistence())
        manager.startConversationEvents(conversationId: "chat")
        manager.composerText = "Keep this draft"
        manager.sendMessage(conversationId: "chat", content: manager.composerText, attachedNotes: [])
        XCTAssertTrue(fetcher.sendRequests.isEmpty)
        XCTAssertEqual(manager.composerText, "Keep this draft")
        XCTAssertNotNil(manager.sendError)
        manager.stopConversationEvents()
    }

    func testRetryInOtherViewPreventsLateRejectionFromUnlockingDraft() async {
        let store = makeSendStore()
        let firstFetcher = ControlledChatFetcher()
        let first = ChatDetailManager(humanActorID: "human", fetcher: firstFetcher, sendPersistence: store)
        first.startConversationEvents(conversationId: "chat")
        first.sendMessage(conversationId: "chat", content: "Original", attachedNotes: [])
        let secondFetcher = ControlledChatFetcher()
        let second = ChatDetailManager(humanActorID: "human", fetcher: secondFetcher, sendPersistence: store)
        second.startConversationEvents(conversationId: "chat")
        second.retryPendingSend(conversationId: "chat")
        firstFetcher.sends[0].send(completion: .failure(.forbidden))
        await drainDelivery()
        XCTAssertEqual(first.pendingSend?.state, .outcomeUnknown)
        XCTAssertFalse(first.composerIsEditable)
        XCTAssertEqual(firstFetcher.sendRequests[0].idempotencyKey, secondFetcher.sendRequests[0].idempotencyKey)
        first.stopConversationEvents()
        second.stopConversationEvents()
    }

    func testRetiredAccountCannotClearItsPendingSendWithALateReceipt() async throws {
        let store = makeSendStore()
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: store)
        manager.startConversationEvents(conversationId: "chat")
        manager.sendMessage(conversationId: "chat", content: "Private draft", attachedNotes: [])
        fetcher.sends[0].send(SendMessageResponse(success: true, data: SendMessageData(message: acknowledgement(fetcher.sendRequests[0]))))
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        await drainDelivery()
        XCTAssertTrue(manager.composerText.isEmpty)
        XCTAssertTrue(manager.messages.isEmpty)
        XCTAssertNotNil(try store.load(actorID: "human", conversationID: "chat"))
        XCTAssertNil(try store.load(actorID: "other", conversationID: "chat"))
    }

    func testMultipleAttachmentsAreRetainedAndRejectedBeforeDispatch() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        manager.composerText = "Keep both choices"
        let notes = ["first", "second"].map { NoteCard(id: $0, title: $0, description: "", isPublic: false, username: "", avatarUrl: nil) }
        manager.updateComposerAttachments(notes)
        manager.sendMessage(conversationId: "chat", content: manager.composerText, attachedNotes: notes)
        XCTAssertTrue(fetcher.sendRequests.isEmpty)
        XCTAssertEqual(manager.composerAttachments, notes)
        XCTAssertEqual(manager.composerText, "Keep both choices")
        manager.stopConversationEvents()
    }

    func testOlderMessageRefreshCannotReplaceNewerResponse() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadConversationDetail(conversationId: "old")
        manager.loadConversationDetail(conversationId: "new")
        fetcher.finishMessages(1, ids: ["new-message"])
        await drainDelivery()
        fetcher.finishMessages(0, ids: ["old-message"])
        fetcher.details[0].send(detail("old"))
        fetcher.details[0].send(completion: .finished)
        await drainDelivery()
        XCTAssertEqual(manager.messages.map(\.id), ["new-message"])
        XCTAssertNil(manager.conversation)
        XCTAssertTrue(manager.isLoading, "The new detail read is still pending")
        fetcher.details[1].send(detail("new"))
        fetcher.details[1].send(completion: .finished)
        await drainDelivery()
        XCTAssertEqual(manager.conversation?.id, "new")
        XCTAssertFalse(manager.isLoading)
        manager.stopConversationEvents()
    }

    func testOldFailureCannotChangeNewErrorOrLoadingState() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadConversationDetail(conversationId: "old")
        manager.loadConversationDetail(conversationId: "new")
        fetcher.messageReads[0].subject.send(completion: .failure(.unauthorized))
        fetcher.details[0].send(completion: .failure(.forbidden))
        await drainDelivery()
        XCTAssertNil(manager.error)
        XCTAssertTrue(manager.isLoading)
        manager.stopConversationEvents()
    }

    func testEventBurstCoalescesRefreshWithoutLosingLatestMessage() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        manager.loadMessages(conversationId: "chat")
        for id in 1...12 {
            fetcher.streams[0].subject.send(ready(id: String(id)))
        }
        await drainDelivery()
        XCTAssertEqual(fetcher.messageReads.count, 1, "Events share the in-flight read")
        fetcher.finishMessages(0, ids: ["before-events"])
        await drainDelivery()
        XCTAssertEqual(fetcher.messageReads.count, 2, "One trailing read must observe the last event")
        XCTAssertTrue(manager.isLoading)
        guard fetcher.messageReads.count >= 2 else { return }
        fetcher.finishMessages(1, ids: ["latest"])
        await drainDelivery()
        XCTAssertEqual(manager.messages.map(\.id), ["latest"])
        XCTAssertFalse(manager.isLoading)
        manager.stopConversationEvents()
    }

    func testRetiredConversationRejectsLateMessagesAndHydration() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "same")
        manager.loadMessages(conversationId: "same")
        fetcher.finishMessages(0, ids: ["before-retirement"], reference: "note")
        await drainDelivery()
        XCTAssertEqual(fetcher.references.count, 1)
        manager.loadMessages(conversationId: "same")
        manager.stopConversationEvents()
        manager.startConversationEvents(conversationId: "same")
        manager.loadMessages(conversationId: "same")
        fetcher.finishMessages(2, ids: ["after-retirement"], reference: "note")
        await drainDelivery()
        fetcher.references[0].send(NoteCard(id: "note", title: "retired", description: "", isPublic: false, username: "", avatarUrl: nil))
        fetcher.references[0].send(completion: .finished)
        await drainDelivery()
        XCTAssertTrue(manager.messages.first?.attachedCards.isEmpty == true, "A retired hydration must not attach old content to the current message")
        fetcher.finishMessages(1, ids: ["late-old-read"])
        await drainDelivery()
        XCTAssertEqual(manager.messages.map(\.id), ["after-retirement"])
        XCTAssertTrue(manager.messages.first?.attachedCards.isEmpty == true)
        manager.stopConversationEvents()
    }

    func testClearRetryKeepsOriginalBoundaryAcrossAccountChangeAndMalformedReceipt() async throws {
        let fetcher = ControlledChatFetcher()
        let actor = "test-" + UUID().uuidString
        let first = ChatDetailManager(humanActorID: actor, fetcher: fetcher, sendPersistence: makeSendStore())
        first.loadMessages(conversationId: "chat")
        fetcher.finishMessages(0, ids: ["old"])
        await drainDelivery()
        await first.clearHistory(through: "old")
        let command = try XCTUnwrap(first.pendingClear)
        XCTAssertEqual(first.messages.map(\.id), ["old"], "An offline clear has no success receipt")
        XCTAssertEqual(fetcher.clears, [command])
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        await first.clearHistory(through: "old")
        let other = ChatDetailManager(humanActorID: "other", fetcher: fetcher, sendPersistence: makeSendStore())
        other.startConversationEvents(conversationId: "chat")
        XCTAssertNil(other.pendingClear)
        other.stopConversationEvents()
        let reopened = ChatDetailManager(humanActorID: actor, fetcher: fetcher, sendPersistence: makeSendStore())
        reopened.startConversationEvents(conversationId: "elsewhere")
        XCTAssertNil(reopened.pendingClear)
        reopened.loadMessages(conversationId: "chat")
        fetcher.finishMessages(1, ids: ["new"])
        await drainDelivery()
        XCTAssertEqual(reopened.pendingClear, command)
        XCTAssertEqual(fetcher.clears, [command], "Switching accounts or reopening cannot replay a clear")
        fetcher.clearResult = .success(ChatClearReceipt(conversation_id: "chat", through_message_id: "new",
                                                        request_id: command.requestID, cleared_at: "2026-12-15T08:00:00Z"))
        await reopened.clearHistory(through: "old")
        XCTAssertEqual(reopened.pendingClear, command)
        XCTAssertEqual(reopened.messages.map(\.id), ["new"])
        fetcher.clearResult = .success(ChatClearReceipt(conversation_id: "chat", through_message_id: "old",
                                                        request_id: command.requestID, cleared_at: "2026-12-15T08:00:00Z"))
        await reopened.clearHistory(through: "old")
        XCTAssertNil(reopened.pendingClear)
        XCTAssertEqual(fetcher.clears, [command, command, command])
        guard fetcher.messageReads.count == 3 else { return XCTFail("Expected fresh server page") }
        fetcher.finishMessages(2, ids: ["new"])
        await drainDelivery()
        XCTAssertEqual(reopened.messages.map(\.id), ["new"])
        reopened.stopConversationEvents()
    }

    func testStaleClearRequiresFreshConfirmationAndNeverAdoptsNewAnchorOnRetry() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: UUID().uuidString, fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadMessages(conversationId: "chat")
        fetcher.finishMessages(0, ids: ["old"])
        await drainDelivery()
        fetcher.clearResult = .failure(.api(statusCode: 409, code: "conflict", message: nil))
        await manager.clearHistory(through: "old")
        XCTAssertNil(manager.pendingClear)
        XCTAssertNotNil(manager.clearError)
        guard fetcher.messageReads.count == 2 else { return XCTFail("Expected history refresh") }
        fetcher.finishMessages(1, ids: ["old", "latest"])
        await drainDelivery()
        XCTAssertEqual(manager.clearAnchor, "latest")
        XCTAssertEqual(fetcher.clears.map(\.throughMessageID), ["old"])
        await manager.clearHistory(through: "latest")
        XCTAssertEqual(fetcher.clears.map(\.throughMessageID), ["old", "latest"])
        XCTAssertNotEqual(fetcher.clears.first?.requestID, fetcher.clears.last?.requestID)
        manager.stopConversationEvents()
    }

    func testOwnerClearDiscardsInFlightLastPageAndPreservesDraft() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadMessages(conversationId: "chat")
        fetcher.finishMessages(0, ids: ["old"])
        await drainDelivery()
        manager.composerText = "Unsent"
        manager.loadMessages(conversationId: "chat")
        fetcher.finishMessages(1, ids: ["first"], pages: 4)
        await drainDelivery()
        XCTAssertEqual(fetcher.messageReads.map(\.page), [1, 1, 4])
        fetcher.streams[0].subject.send(ChatConversationEvent(name: "history.cleared", id: "5", data: Data(
            #"{"conversation_id":"chat","request_id":"1d78076f-b578-4198-9b5c-34d4fb4329d4","through_message_id":"old","cleared_at":"2026-12-15T01:00:00Z"}"#.utf8)))
        await drainDelivery()
        XCTAssertEqual(manager.composerText, "Unsent")
        XCTAssertTrue(manager.messages.isEmpty)
        fetcher.finishMessages(2, ids: ["late"])
        await drainDelivery()
        XCTAssertTrue(manager.displayMessages.isEmpty)
        XCTAssertEqual(fetcher.messageReads.map(\.page), [1, 1, 4, 1])
        guard fetcher.messageReads.count == 4 else { return }
        fetcher.finishMessages(3, ids: [], pages: 0)
        await drainDelivery()
        XCTAssertTrue(manager.displayMessages.isEmpty)
        manager.loadMessages(conversationId: "chat")
        fetcher.finishMessages(4, ids: ["new"])
        await drainDelivery()
        XCTAssertEqual(manager.messages.map(\.id), ["new"])
        manager.stopConversationEvents()
    }

    func testClearingBetweenPagesFindsTheRemainingNewRound() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadMessages(conversationId: "chat")
        fetcher.finishMessages(0, ids: ["oldest"], pages: 4)
        await drainDelivery()
        fetcher.finishMessages(1, ids: [], pages: 1)
        await drainDelivery()
        XCTAssertEqual(fetcher.messageReads.map(\.page), [1, 4, 1])
        guard fetcher.messageReads.count == 3 else { return }
        fetcher.finishMessages(2, ids: ["new"])
        await drainDelivery()
        XCTAssertEqual(manager.messages.map(\.id), ["new"])
        manager.stopConversationEvents()
    }

    func testClearInvalidatesOldListReadAndOnlyTheAffectedPreview() async {
        let visibility = ChatHistoryVisibilityDependency()
        let fetcher = ControlledListFetcher()
        let manager = ChatManager(humanActorID: "human", fetcher: fetcher)
        manager.bindVisibility(visibility)
        manager.loadConversations()
        fetcher.publish(0, preview: "old")
        await drainDelivery()
        manager.refreshConversations()
        fetcher.publish(1, preview: "stale")
        visibility.accountClears.send(("human", "chat"))
        await drainDelivery()
        XCTAssertEqual(manager.conversations.count, 2)
        XCTAssertNil(manager.conversations.first?.lastMessage)
        XCTAssertEqual(manager.conversations.last?.lastMessage?.content, "unrelated")
        XCTAssertEqual(fetcher.reads.count, 3)
        guard fetcher.reads.count == 3 else { return }
        fetcher.publish(2, preview: "new")
        await drainDelivery()
        XCTAssertEqual(manager.conversations.first?.lastMessage?.content, "new")
        manager.refreshConversations()
        fetcher.publish(3, preview: "signed out")
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        await drainDelivery()
        XCTAssertTrue(manager.conversations.isEmpty)
    }

    func testLatestPageStillUsesServerPagination() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadMessages(conversationId: "chat")
        fetcher.finishMessages(0, ids: ["oldest"], pages: 3)
        await drainDelivery()
        XCTAssertEqual(fetcher.messageReads.map(\.page), [1, 3])
        XCTAssertEqual(fetcher.messageReads.map(\.perPage), [20, 20])
        fetcher.finishMessages(1, ids: ["newest"], pages: 3)
        await drainDelivery()
        XCTAssertEqual(manager.messages.map(\.id), ["newest"])
        manager.stopConversationEvents()
    }

    func testDuplicateEventsDoNotRefreshAgainOrRestoreOldFailure() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        fetcher.streams[0].subject.send(ready(id: "20"))
        await drainDelivery()
        fetcher.finishMessages(0, ids: ["reply"])
        await drainDelivery()
        fetcher.streams[0].subject.send(ready(id: "20"))
        fetcher.streams[0].subject.send(ChatConversationEvent(name: "agent.response_ready", id: "19", data: Data(#"{"status":"retry_available","source_message_id":"source"}"#.utf8)))
        await drainDelivery()
        XCTAssertEqual(fetcher.messageReads.count, 1)
        XCTAssertEqual(manager.agentDeliveryState, .idle)
        manager.stopConversationEvents()
    }

    func testOldFailureDoesNotHideNewReplyAndRemainsRecoverableAfterItsSuccess() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        let events = [
            ("agent.thinking", #"{"source_message_id":"old"}"#),
            ("agent.thinking", #"{"source_message_id":"new"}"#),
            ("agent.response_ready", #"{"status":"retry_available","source_message_id":"old"}"#)
        ]
        for (index, event) in events.enumerated() {
            fetcher.streams[0].subject.send(ChatConversationEvent(name: event.0, id: String(index + 1), data: Data(event.1.utf8)))
        }
        await drainDelivery()
        XCTAssertEqual(manager.agentDeliveryState, .thinking)
        fetcher.streams[0].subject.send(ChatConversationEvent(name: "agent.response_ready", id: "4", data: Data(#"{"status":"succeeded","source_message_id":"batch","source_message_ids":["new"]}"#.utf8)))
        await drainDelivery()
        XCTAssertEqual(manager.agentDeliveryState, .retryAvailable(sourceMessageID: "old"))
        manager.stopConversationEvents()
    }

    func testReconnectUsesLastAcceptedCursorAndStopsAfterRetirement() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        fetcher.streams[0].subject.send(ChatConversationEvent(name: "agent.thinking", id: "42", data: Data(#"{"source_message_id":"source"}"#.utf8)))
        fetcher.streams[0].subject.send(completion: .finished)
        let reconnected = expectation(description: "reconnected")
        fetcher.onStream = { reconnected.fulfill() }
        await fulfillment(of: [reconnected], timeout: 3)
        XCTAssertEqual(fetcher.streams.last?.cursor, "42")
        manager.stopConversationEvents()
        let extraConnection = expectation(description: "no connection after stop")
        extraConnection.isInverted = true
        fetcher.onStream = { extraConnection.fulfill() }
        fetcher.streams.last?.subject.send(completion: .finished)
        await fulfillment(of: [extraConnection], timeout: 1.2)
    }

    func testLateSendCannotReopenRetiredConversation() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "old")
        manager.sendMessage(conversationId: "old", content: "hello", attachedNotes: [])
        // Queue delivery before changing scope; correctness must not depend on
        // whether the network still supports canceling an already committed send.
        fetcher.sends[0].send(SendMessageResponse(success: true, data: SendMessageData(message: acknowledgement(fetcher.sendRequests[0], conversationID: "old", id: "late"), eventId: 12)))
        manager.startConversationEvents(conversationId: "new")
        await drainDelivery()
        XCTAssertTrue(manager.messages.isEmpty)
        XCTAssertTrue(fetcher.messageReads.isEmpty)
        XCTAssertEqual(fetcher.streams.last?.conversationID, "new")
        manager.stopConversationEvents()
    }

    func testAuthenticationRetirementSynchronouslyClearsAndRejectsOldCallbacks() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadMessages(conversationId: "chat")
        fetcher.finishMessages(0, ids: ["private"])
        await drainDelivery()
        NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        XCTAssertTrue(manager.messages.isEmpty, "Revocation must not wait for a later main-queue turn")
        manager.loadMessages(conversationId: "chat")
        XCTAssertEqual(fetcher.messageReads.count, 1, "An old account's manager cannot reactivate")
        manager.stopConversationEvents()
    }

    func testSendAcknowledgementDoesNotSkipUnconsumedStreamEvents() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        fetcher.streams[0].subject.send(ChatConversationEvent(name: "agent.thinking", id: "40", data: Data(#"{"source_message_id":"old"}"#.utf8)))
        await drainDelivery()
        manager.sendMessage(conversationId: "chat", content: "next", attachedNotes: [])
        fetcher.sends[0].send(SendMessageResponse(success: true, data: SendMessageData(message: acknowledgement(fetcher.sendRequests[0], conversationID: "chat", id: "next"), eventId: 50)))
        await drainDelivery()
        XCTAssertEqual(fetcher.streams.count, 1, "An acknowledgement is not proof that events 41...49 were consumed")
        fetcher.streams[0].subject.send(ChatConversationEvent(name: "agent.response_ready", id: "45", data: Data(#"{"status":"retry_available","source_message_id":"old"}"#.utf8)))
        await drainDelivery()
        XCTAssertEqual(manager.agentDeliveryState, .retryAvailable(sourceMessageID: "old"))
        manager.stopConversationEvents()
    }

    func testLateRetryAcceptanceCannotReopenReplyCompletedByStream() async {
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.startConversationEvents(conversationId: "chat")
        manager.retryAgentReply(conversationId: "chat", sourceMessageId: "source")
        fetcher.streams[0].subject.send(ready(id: "1"))
        await drainDelivery()
        fetcher.retries[0].send(AgentReplyRetryResponse(success: true, data: AgentReplyRetryData(status: "accepted", sourceMessageId: "source")))
        fetcher.retries[0].send(completion: .finished)
        await drainDelivery()
        XCTAssertEqual(manager.agentDeliveryState, .idle)
        manager.stopConversationEvents()
    }

    func testPresentationPreservesOrderOwnershipAndSyntheticBaseline() async {
        for count in [20, 500] {
            let fetcher = ControlledChatFetcher()
            let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
            manager.loadMessages(conversationId: "chat")
            let values = (0..<count).reversed().map { index in
                APIChatMessage(id: "m-\(index)", content: "Synthetic \(index)", senderId: index.isMultiple(of: 2) ? "human" : "agent", receiverId: "human", createdAt: String(format: "2010-01-02T00:%02d:%02dZ", index / 60, index % 60), messageType: "text", isFromCurrentUser: false)
            }
            fetcher.messageReads[0].subject.send(MessagesListResponse(success: true, data: MessagesListData(items: values, pagination: ChatPagination(page: 1, perPage: count, total: count, pages: 1, hasNext: false, hasPrev: false))))
            let preparationStart = ContinuousClock.now
            await drainDelivery()
            let preparation = preparationStart.duration(to: .now)
            let readStart = ContinuousClock.now
            var displayed: [ChatMessage] = []
            for _ in 0..<10 { displayed = manager.displayMessages }
            let repeatedReads = readStart.duration(to: .now)
            XCTAssertEqual(displayed.first?.id, "m-0")
            XCTAssertEqual(displayed.last?.id, "m-\(count - 1)")
            XCTAssertTrue(displayed.first?.isFromMe == true)
            XCTAssertFalse(displayed[1].isFromMe)
            XCTAssertEqual(displayed.count, count)
            print("CHAT_SYNTHETIC count=\(count) publication=\(preparation) displayReads10=\(repeatedReads)")
            manager.stopConversationEvents()
        }
    }

    func testPresentationTracksHydrationPartnerAvatarAndHistoryClear() async throws {
        let suite = "ChatDetailManagerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let visibility = ChatHistoryVisibilityDependency(visibility: ChatHistoryVisibility(persistence: UserDefaultsChatHistoryCutoffPersistence(defaults: defaults)))
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.bindVisibility(visibility)
        manager.loadConversationDetail(conversationId: "chat")
        fetcher.details[0].send(detail("chat"))
        fetcher.details[0].send(completion: .finished)
        fetcher.finishMessages(0, ids: ["with-note"], reference: "note")
        await drainDelivery()
        let note = NoteCard(id: "note", title: "Hydrated", description: "", isPublic: false, username: "", avatarUrl: nil)
        fetcher.references[0].send(note)
        fetcher.references[0].send(completion: .finished)
        ChoraAvatarUpdate(actorID: "agent", avatarURL: "avatar-new")?.post()
        await drainDelivery()
        XCTAssertEqual(manager.displayMessages.first?.attachedNotes, [note])
        XCTAssertEqual(manager.displayMessages.first?.avatarURL, "avatar-new")
        visibility.clear(actorID: "human", at: Date(timeIntervalSince1970: 2_000_000_000))
        await drainDelivery()
        XCTAssertTrue(manager.displayMessages.isEmpty)
        manager.stopConversationEvents()
    }

    func testEventParserSyntheticBaseline() {
        for count in [20, 500] {
            let bytes = Data((0..<count).map { "event: agent.response_ready\nid: \($0)\ndata: {\"status\":\"succeeded\",\"source_message_id\":\"synthetic\"}\n\n" }.joined().utf8)
            var parser = ChatServerSentEventParser()
            let start = ContinuousClock.now
            let events = parser.append(bytes)
            let updates = events.compactMap(ChatAgentDeliveryReducer.reduce)
            let elapsed = start.duration(to: .now)
            XCTAssertEqual(events.count, count)
            XCTAssertEqual(updates.count, count)
            print("CHAT_SSE_SYNTHETIC events=\(count) bytes=\(bytes.count) parseAndReduce=\(elapsed)")
        }
    }

    func testCachedPresentationRespondsToTimeZoneChange() async throws {
        let previousZone = NSTimeZone.default
        defer { NSTimeZone.default = previousZone }
        NSTimeZone.default = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let fetcher = ControlledChatFetcher()
        let manager = ChatDetailManager(humanActorID: "human", fetcher: fetcher, sendPersistence: makeSendStore())
        manager.loadMessages(conversationId: "chat")
        let value = APIChatMessage(id: "midnight", content: "hello", senderId: "human", receiverId: "agent", createdAt: "2010-01-01T23:00:00Z", messageType: "text", isFromCurrentUser: true)
        fetcher.messageReads[0].subject.send(MessagesListResponse(success: true, data: MessagesListData(items: [value], pagination: ChatPagination(page: 1, perPage: 20, total: 1, pages: 1, hasNext: false, hasPrev: false))))
        await drainDelivery()
        XCTAssertEqual(manager.displayMessages.first?.timestamp, "2010-01-01")
        NSTimeZone.default = try XCTUnwrap(TimeZone(secondsFromGMT: 7200))
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        await drainDelivery()
        XCTAssertEqual(manager.displayMessages.first?.timestamp, "2010-01-02")
        XCTAssertEqual(fetcher.messageReads.count, 1, "A display condition change must not refetch messages")
        manager.stopConversationEvents()
    }

    private func detail(_ id: String) -> ChatDetailResponse {
        ChatDetailResponse(success: true, data: ChatDetailConversation(id: id, partner: ChatPartner(id: "agent", username: nil, avatarUrl: nil), createdAt: "2026-11-20T00:00:00Z", lastMessageTime: nil))
    }

    private func ready(id: String) -> ChatConversationEvent {
        ChatConversationEvent(name: "agent.response_ready", id: id, data: Data(#"{"status":"succeeded","source_message_id":"source"}"#.utf8))
    }

    private func message(_ id: String) -> APIChatMessage {
        APIChatMessage(id: id, content: "hello", senderId: "human", receiverId: "agent", createdAt: "2026-11-20T00:00:00Z", messageType: "text", isFromCurrentUser: true)
    }

    private func makeSendStore() -> any ChatSendAttemptPersisting {
        let suite = "ChatDetailSendTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return UserDefaultsChatSendAttemptStore(defaults: defaults, keyPrefix: "test")
    }

    private func acknowledgement(_ request: SendMessageRequest, conversationID: String = "chat", id: String = "accepted") -> APIChatMessage {
        APIChatMessage(id: id, content: request.content.trimmingCharacters(in: .whitespacesAndNewlines), senderId: "human", receiverId: "agent", createdAt: "2026-11-28T00:00:00Z", messageType: "text", referencedAssetId: request.attachedCardId, isFromCurrentUser: true, conversationID: conversationID, idempotencyKey: request.idempotencyKey.uuidString.lowercased(), sourceType: "HUMAN")
    }

    private func drainDelivery() async {
        // The publishers deliver through the main queue. A FIFO barrier observes
        // callbacks already queued by the controlled transport, without sleeps.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

@MainActor
private final class ControlledListFetcher: ChatConversationFetching {
    var reads: [PassthroughSubject<ConversationsResponse, NetworkError>] = []

    func getConversations() -> AnyPublisher<ConversationsResponse, NetworkError> {
        let read = PassthroughSubject<ConversationsResponse, NetworkError>()
        reads.append(read)
        return read.eraseToAnyPublisher()
    }

    func publish(_ index: Int, preview: String) {
        let items = ["chat", "other"].map { id in
            Conversation(id: id, partner: ChatPartner(id: id, username: nil, avatarUrl: nil),
                         lastMessage: LastMessage(content: id == "chat" ? preview : "unrelated",
                                                  createdAt: "2026-12-15T12:00:00Z", senderId: id),
                         unreadCount: 0, createdAt: "2026-12-15T11:00:00Z")
        }
        let pagination = ChatPagination(page: 1, perPage: 20, total: 2, pages: 1, hasNext: false, hasPrev: false)
        reads[index].send(ConversationsResponse(success: true, data: ConversationsData(items: items, pagination: pagination)))
        reads[index].send(completion: .finished)
    }
}

@MainActor
private final class ControlledChatFetcher: ChatDetailFetching {
    struct MessageRead {
        let conversationID: String
        let page: Int
        let perPage: Int
        let subject = PassthroughSubject<MessagesListResponse, NetworkError>()
    }
    struct Stream {
        let conversationID: String
        let cursor: String?
        let subject = PassthroughSubject<ChatConversationEvent, NetworkError>()
    }
    var messageReads: [MessageRead] = []
    var details: [PassthroughSubject<ChatDetailResponse, NetworkError>] = []
    var streams: [Stream] = []
    var references: [PassthroughSubject<NoteCard, NetworkError>] = []
    var sends: [PassthroughSubject<SendMessageResponse, NetworkError>] = []
    var sendRequests: [SendMessageRequest] = []
    var retries: [PassthroughSubject<AgentReplyRetryResponse, NetworkError>] = []
    var onStream: (() -> Void)?
    var saves: [String] = []
    var savedID = "saved"
    var saveHook: (() -> Void)?
    var sourceCards: [ChatSourceCard] = []
    var permitted: Set<String> = []
    func chatSourceCards(_ ids: [String], actorID: String) async throws -> [ChatSourceCard] { sourceCards }
    func saveChatNote(conversation: String, message: String, actorID: String) async throws -> String {
        saves.append(message)
        saveHook?()
        return savedID
    }
    func verifyChatNote(_ id: String, actorID: String) async throws {
        if !permitted.contains(id) { throw NetworkError.forbidden }
    }
    func finishPage(_ items: [APIChatMessage]) {
        let page = ChatPagination(page: 1, perPage: 20, total: items.count, pages: 1, hasNext: false, hasPrev: false)
        messageReads.last?.subject.send(.init(success: true, data: .init(items: items, pagination: page)))
        messageReads.last?.subject.send(completion: .finished)
    }
    var clears: [ChatClearCommand] = []
    var clearResult: Result<ChatClearReceipt, NetworkError> = .failure(.timeout)

    func clearHistory(_ command: ChatClearCommand) async throws -> ChatClearReceipt {
        clears.append(command)
        return try clearResult.get()
    }

    func getConversationDetail(conversationId: String) -> AnyPublisher<ChatDetailResponse, NetworkError> {
        let subject = PassthroughSubject<ChatDetailResponse, NetworkError>()
        details.append(subject)
        return subject.eraseToAnyPublisher()
    }
    func getMessages(conversationId: String, page: Int, perPage: Int) -> AnyPublisher<MessagesListResponse, NetworkError> {
        let read = MessageRead(conversationID: conversationId, page: page, perPage: perPage)
        messageReads.append(read)
        return read.subject.eraseToAnyPublisher()
    }
    func sendMessage(conversationId: String, request: SendMessageRequest) -> AnyPublisher<SendMessageResponse, NetworkError> {
        let subject = PassthroughSubject<SendMessageResponse, NetworkError>()
        sendRequests.append(request)
        sends.append(subject)
        return subject.eraseToAnyPublisher()
    }
    func retryAgentReply(conversationId: String, sourceMessageId: String) -> AnyPublisher<AgentReplyRetryResponse, NetworkError> {
        let subject = PassthroughSubject<AgentReplyRetryResponse, NetworkError>()
        retries.append(subject)
        return subject.eraseToAnyPublisher()
    }
    func streamConversationEvents(conversationId: String, lastEventID: String?) -> AnyPublisher<ChatConversationEvent, NetworkError> {
        let stream = Stream(conversationID: conversationId, cursor: lastEventID)
        streams.append(stream)
        onStream?()
        return stream.subject.eraseToAnyPublisher()
    }
    func getReferencedNote(cardId: String) -> AnyPublisher<NoteCard, NetworkError> {
        let subject = PassthroughSubject<NoteCard, NetworkError>()
        references.append(subject)
        return subject.eraseToAnyPublisher()
    }
    func finishMessages(_ index: Int, ids: [String], pages: Int = 1, reference: String? = nil) {
        let read = messageReads[index]
        let messages = ids.map { APIChatMessage(id: $0, content: $0, senderId: "agent", receiverId: "human", createdAt: "2026-11-20T00:00:00Z", messageType: "text", referencedAssetId: reference, isFromCurrentUser: false) }
        read.subject.send(MessagesListResponse(success: true, data: MessagesListData(items: messages, pagination: ChatPagination(page: read.page, perPage: read.perPage, total: pages * 20, pages: pages, hasNext: read.page < pages, hasPrev: read.page > 1))))
        read.subject.send(completion: .finished)
    }
}

@MainActor
private struct FailingChatSendPersistence: ChatSendAttemptPersisting {
    func load(actorID: String, conversationID: String) throws -> ChatSendAttempt? { nil }
    func save(_ attempt: ChatSendAttempt, replacing expected: ChatSendAttempt?) throws { throw ChatSendPersistenceError.writeFailed }
    func remove(_ expected: ChatSendAttempt) throws { throw ChatSendPersistenceError.writeFailed }
}

@MainActor
final class IsolatedChatHandoffTests: XCTestCase {
    func testCompleteReplyOpensCurrentOwnerNotesAndSavesOnlyOnRequest() async throws {
        struct Fixture: Decodable { let origin, email, password, conversation, query, answer, primary, secondary: String }
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CHORAI_UI_TEST_CHAT_FIXTURE"], let step = env["CHORAI_UI_TEST_CHAT_STEP"] else {
            throw XCTSkip("Requires the local chat worker and Web handoff")
        }
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: f.origin), url.host == "127.0.0.1", url.port != nil,
              APIConfiguration.baseURL == f.origin, f.email == "owner@example.invalid" else {
            return XCTFail("Expected isolated chat origin")
        }
        let auth = AuthManager.shared
        auth.invalidateLocalSession()
        defer { auth.invalidateLocalSession() }
        _ = try await NetworkManager.firstValue(auth.login(identifier: f.email, password: f.password))
        guard auth.canEnterProduct, auth.currentUser?.id == "act_editor_owner" else { return XCTFail("chat login") }
        await LocalNotesController.shared.refreshAccess().value
        let manager = ChatDetailManager()
        defer { manager.stopConversationEvents() }
        manager.loadConversationDetail(conversationId: f.conversation)
        let deadline = ContinuousClock.now + .seconds(35)
        func waitUntil(_ condition: () -> Bool) async throws {
            while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(80)) }
        }
        try await waitUntil { !manager.isLoading }
        guard manager.conversation?.id == f.conversation else { return XCTFail("chat detail") }
        if step == "chat-ask" {
            manager.sendMessage(conversationId: f.conversation, content: f.query, attachedNotes: [])
            try await waitUntil { !manager.isSending }
            guard manager.sendError == nil else { return XCTFail("chat send") }
        }
        try await waitUntil { manager.displayMessages.contains { $0.content == f.answer && $0.sources.first?.preview != nil } }
        guard let reply = manager.displayMessages.first(where: { $0.content == f.answer }) else { return XCTFail("chat answer") }
        XCTAssertEqual(manager.displayMessages.filter { $0.content == f.answer }.count, 1)
        guard reply.sources.map(\.id) == [f.primary, f.secondary], let primary = reply.sources.first,
              primary.preview != nil else { return XCTFail("chat source") }
        if step == "chat-changed" {
            XCTAssertTrue(primary.changed)
            XCTAssertNil(reply.sources.last?.preview)
            let unavailable = await manager.mayOpenNote(f.secondary, messageID: reply.id)
            XCTAssertFalse(unavailable)
            guard case .open(let saved) = reply.noteAction else { return XCTFail("chat history") }
            let opened = await manager.mayOpenNote(saved, messageID: reply.id)
            XCTAssertTrue(opened, "chat open")
            do {
                _ = try await NetworkManager.shared.saveChatNote(conversation: f.conversation, message: reply.id, actorID: "act_editor_owner")
                XCTFail("chat save must recheck authority")
            } catch let error as NetworkError { XCTAssertTrue([403, 409].contains(error.cardReadStatus ?? 0)) }
        } else {
            XCTAssertFalse(primary.changed)
            XCTAssertNotNil(reply.sources.last?.preview)
            XCTAssertEqual(reply.noteAction, .save)
            XCTAssertEqual(manager.displayMessages.first(where: { $0.content == f.query })?.noteAction, .save)
            let sourceOpened = await manager.mayOpenNote(f.primary, messageID: reply.id)
            XCTAssertTrue(sourceOpened, "chat open source")
            if step == "chat-save" {
                await manager.saveNote(messageID: reply.id)
                guard case .open(let saved) = manager.displayMessages.first(where: { $0.id == reply.id })?.noteAction else {
                    return XCTFail("chat save")
                }
                let opened = await manager.mayOpenNote(saved, messageID: reply.id)
                XCTAssertTrue(opened, "chat open saved")
            }
        }
        manager.stopConversationEvents()
        _ = try await NetworkManager.firstValue(auth.logoutCurrentSession())
        XCTAssertTrue(manager.displayMessages.isEmpty)
    }
}
