import CoreFlow
import XCTest
@testable import BlockNoteEditor

final class BlockNoteBridgeSessionTests: XCTestCase {

    func testOfflineCanvasPhotoHasAnExactAttachmentBindingAndNoDisplayURLInTheBody() throws {
        let id = UUID().uuidString
        let ref = NoteSyncPayload.localMediaRef(uploadID: id)
        let preview = try NoteAttachmentFiles.previewURL(uploadID: id).absoluteString
        let wrong = NoteSyncPayload.localMediaRef(uploadID: UUID().uuidString)
        let raw = #"[{"id":"b","type":"canvas","props":{"sceneData":"{\"version\":1,\"strokes\":[],\"objects\":[{\"id\":\"p\",\"type\":\"image\",\"x\":0.5,\"y\":0.6,\"mediaRef\":\"\#(ref)\"}]}"}}]"#
        let input = BlockNoteInitialDocument(contentJSON: raw, fallbackMarkdown: "",
            displayURLsByMediaReference: [ref: preview, wrong: preview, "local-note-attachment:other": preview])
        var session = BlockNoteEditorBridgeSession(document: input, editable: true)
        let command = try XCTUnwrap(session.navigationFinished().commands.first)
        let data = try JSONEncoder().encode(command)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["canvasPreviews"] as? [String: String], [ref: preview])
        let body = try XCTUnwrap(payload["documentJSON"] as? String)
        XCTAssertTrue(body.contains(ref))
        XCTAssertFalse(body.contains(preview))
    }

    func testNoteToolAtomsNeverGainContentOrPersistPrivateDisplayURLs() throws {
        let ref = "med_0123456789abcdef"
        let preview = "chorai-note-media://attachment/photo"
        let scene = #"{"version":1,"strokes":[],"objects":[{"id":"c","type":"image","x":0.5,"y":0.5,"mediaRef":"med_0123456789abcdef"}]}"#
        let map = #"{"nodes":[{"id":"a","type":"mindmap","position":{"x":1,"y":1},"data":{"label":"Idea"}}],"edges":[]}"#
        let atoms: [[String: Any]] = [
            ["id":"a", "type":"mindmap", "props":["graphData":map], "children":[]],
            ["id":"b", "type":"canvas", "props":["sceneData":scene], "children":[]]
        ]
        for withTable in [false,true] {
            var blocks = atoms
            if withTable {
                blocks.append(["id":"t","type":"table","props":[:],"content":["type":"tableContent","rows":[["cells":[[]]]]],"children":[]])
            }
            blocks.append(["id":"p","type":"paragraph","props":[:],"content":[],"children":[]])
            let raw = try JSONSerialization.data(withJSONObject: blocks)
            let input = BlockNoteInitialDocument(contentJSON: String(decoding: raw, as: UTF8.self),
                fallbackMarkdown: "", displayURLsByMediaReference: [ref:preview,"med_aaaaaaaaaaaaaaaa":"https://example.org/wrong"])
            var session = BlockNoteEditorBridgeSession(document: input, editable: true)
            let command = try XCTUnwrap(session.navigationFinished().commands.first)
            let data = try JSONEncoder().encode(command)
            XCTAssertEqual(try JSONDecoder().decode(BlockNoteEditorCommand.self, from: data), command)
            let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(message["canvasPreviews"] as? [String: String], [ref:preview])
            let runtime = try XCTUnwrap(message["documentJSON"] as? String)
            XCTAssertFalse(runtime.contains(preview))
            var decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(runtime.utf8)) as? [[String: Any]])
            XCTAssertNil(decoded[0]["content"])
            XCTAssertNil(decoded[1]["content"])
            decoded[decoded.count-1]["content"] = [["type":"text","text":"Continue","styles":[:]]]
            let changed = try JSONSerialization.data(withJSONObject: decoded)
            _ = session.receive(.ready(protocolVersion: 3, schemaVersion: 1))
            let snap = try XCTUnwrap(session.receive(.snapshot(requestID: "tools", revision: 1,
                contentJSON: String(decoding: changed, as: UTF8.self), fallbackMarkdown: "Continue")).snapshot)
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snap.contentJSON.utf8)) as? [[String: Any]])
            XCTAssertEqual(Array(saved.dropLast()) as NSArray, Array(blocks.dropLast()) as NSArray)
            XCTAssertTrue(snap.contentJSON.contains("Continue"))
            XCTAssertFalse(snap.contentJSON.contains(preview))
        }
    }

    func testResolvedImageDisplayURLDoesNotChangeCommittedDocument() throws {
        for envelope in [false, true] {
            for sparse in [false, true] {
                for storedURL in ["https://cdn.chorai.example/history/image.png", nil] as [String?] {
                    let raw = try imageProjectionDocument(envelope: envelope, sparse: sparse, storedURL: storedURL)
                    var (session, runtime) = try imageProjectionSession(raw)
                    let snapshot = try XCTUnwrap(session.receive(.snapshot(requestID: "read-only", revision: 1,
                        contentJSON: runtime, fallbackMarkdown: "Evidence")).snapshot)
                    let expected = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as AnyObject
                    let actual = try JSONSerialization.jsonObject(with: Data(snapshot.contentJSON.utf8)) as AnyObject
                    XCTAssertTrue(expected.isEqual(actual), "Display resolution must preserve the complete document")
                    let before = CardEditingDraft(title: nil, content: "Evidence", contentJSON: raw, tags: [], isPublic: false)
                    let after = CardEditingDraft(title: nil, content: snapshot.fallbackMarkdown,
                        contentJSON: snapshot.contentJSON, tags: [], isPublic: false)
                    XCTAssertTrue(after.isCommitEquivalent(to: before), "Read-only display must remain a clean editor draft")
                    let changed = session.receive(.documentChanged(revision: 2, contentJSON: runtime, fallbackMarkdown: "Evidence"))
                    guard case let .documentChanged(body)? = changed.events.first else { return XCTFail("Expected body event") }
                    XCTAssertEqual(body.contentJSON, snapshot.contentJSON)
                }
            }
        }
    }

    func testResolvedImageStillPersistsCaptionChanges() throws {
        for envelope in [false, true] {
            let storedURL = "https://cdn.chorai.example/history/image.png"
            let raw = try imageProjectionDocument(envelope: envelope, sparse: true, storedURL: storedURL)
            var (session, runtime) = try imageProjectionSession(raw)
            runtime = try changingImageProps(in: runtime, to: ["caption": "Changed evidence"])
            let snapshot = try XCTUnwrap(session.receive(.snapshot(requestID: "caption", revision: 1,
                contentJSON: runtime, fallbackMarkdown: "Changed evidence")).snapshot)
            let saved = try imageProps(in: snapshot.contentJSON)
            XCTAssertEqual(saved["mediaRef"] as? String, "med_0123456789abcdef")
            XCTAssertEqual(saved["url"] as? String, storedURL)
            XCTAssertEqual(saved["caption"] as? String, "Changed evidence")
            let original = CardEditingDraft(title: nil, content: "Evidence", contentJSON: raw, tags: [], isPublic: false)
            let changed = CardEditingDraft(title: nil, content: snapshot.fallbackMarkdown,
                contentJSON: snapshot.contentJSON, tags: [], isPublic: false)
            XCTAssertFalse(changed.isCommitEquivalent(to: original))
        }
    }

    func testResolvedImageReplacementDoesNotReuseOldMediaAuthority() throws {
        for envelope in [false, true] {
            let raw = try imageProjectionDocument(envelope: envelope, sparse: false, storedURL: nil)
            var (session, runtime) = try imageProjectionSession(raw)
            let replacement = "chorai-note-media://attachment/new-upload"
            runtime = try changingImageProps(in: runtime, to: ["url": replacement])
            let snapshot = try XCTUnwrap(session.receive(.snapshot(requestID: "replacement", revision: 1,
                contentJSON: runtime, fallbackMarkdown: "Evidence")).snapshot)
            let saved = try imageProps(in: snapshot.contentJSON)
            XCTAssertNil(saved["mediaRef"])
            XCTAssertEqual(saved["url"] as? String, replacement)
        }
    }

    func testSparseOrdinaryImageResizeIsPreserved() throws {
        for envelope in [false, true] {
            let raw = try imageProjectionDocument(envelope: envelope, sparse: true, storedURL: nil)
            var (session, runtime) = try imageProjectionSession(raw)
            runtime = try changingImageProps(in: runtime, to: ["previewWidth": 333])
            let snapshot = try XCTUnwrap(session.receive(.snapshot(requestID: "resize", revision: 1,
                contentJSON: runtime, fallbackMarkdown: "Evidence")).snapshot)
            let saved = try imageProps(in: snapshot.contentJSON)
            XCTAssertEqual(saved["previewWidth"] as? Int, 333)
            XCTAssertEqual(saved["mediaRef"] as? String, "med_0123456789abcdef")
            XCTAssertNil(saved["url"])
        }
    }

    private func imageProps(in json: String) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let blocks = try XCTUnwrap((object as? [[String: Any]]) ?? (object as? [String: Any])?["blocks"] as? [[String: Any]])
        return try XCTUnwrap(blocks.first?["props"] as? [String: Any])
    }

    private func changingImageProps(in json: String, to changes: [String: Any]) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        var root = object as? [String: Any]
        var blocks = try XCTUnwrap((object as? [[String: Any]]) ?? root?["blocks"] as? [[String: Any]])
        var props = try XCTUnwrap(blocks[0]["props"] as? [String: Any])
        props.merge(changes) { _, new in new }
        blocks[0]["props"] = props
        if root != nil { root?["blocks"] = blocks }
        return String(decoding: try JSONSerialization.data(withJSONObject: root as Any? ?? blocks), as: UTF8.self)
    }

    private func imageProjectionDocument(envelope: Bool, sparse: Bool, storedURL: String?) throws -> String {
        var props: [String: Any] = ["mediaRef": "med_0123456789abcdef", "name": "Image"]
        if !sparse {
            props.merge(["backgroundColor": "default", "caption": "Evidence", "previewWidth": 960,
                         "showPreview": true, "textAlignment": "left"]) { _, new in new }
        }
        props["url"] = storedURL
        let blocks: [[String: Any]] = [["id": "blk_image", "type": "image", "props": props, "content": [], "children": []]]
        let object: Any = envelope ? ["blocks": blocks, "editor_kind": "blocknote", "schema_version": 1] : blocks
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func imageProjectionSession(_ raw: String) throws -> (BlockNoteEditorBridgeSession, String) {
        let preview = "chorai-note-media://attachment/resolved-preview"
        var session = BlockNoteEditorBridgeSession(document: .existingCard(contentJSON: raw,
            fallbackMarkdown: "Evidence", displayURLsByMediaReference: ["med_0123456789abcdef": preview]), editable: true)
        guard case let .initialize(_, value, _, _, _, _) = session.navigationFinished().commands.first else {
            throw NSError(domain: "Expected initialize", code: 1)
        }
        let json = try XCTUnwrap(value)
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let blocks = try XCTUnwrap((object as? [[String: Any]]) ?? (object as? [String: Any])?["blocks"] as? [[String: Any]])
        XCTAssertEqual((blocks[0]["props"] as? [String: Any])?["url"] as? String, preview)
        _ = session.receive(.ready(protocolVersion: 3, schemaVersion: 1))
        return (session, json)
    }

    func testExistingCardUsesOrdinaryProfileForSparseAndCompleteEnvelopes() throws {
        let committed = #"{"blocks":[{"children":[],"content":[{"styles":{},"text":"Merged body","type":"text"}],"id":"blk_sec_01","props":{},"type":"paragraph"}],"editor_kind":"blocknote","schema_version":1}"#
        XCTAssertEqual(
            BlockNoteInitialDocument.existingCard(
                contentJSON: committed,
                fallbackMarkdown: "Merged body"
            ).profile,
            .standard
        )

        let standard = #"{"blocks":[{"children":[{"children":[],"content":[{"styles":{"italic":true},"text":"Nested detail","type":"text"}],"id":"blk_nested","props":{"backgroundColor":"default","textAlignment":"left","textColor":"default"},"type":"paragraph"}],"content":[{"styles":{},"text":"Regular body","type":"text"}],"id":"blk_regular","props":{"backgroundColor":"default","textAlignment":"left","textColor":"default"},"type":"paragraph"},{"children":[],"content":[],"id":"blk_image","props":{"backgroundColor":"default","caption":"Evidence","mediaRef":"med_0123456789abcdef","name":"Merged image","previewWidth":960,"semanticRole":"evidence","showPreview":true,"textAlignment":"right","url":"https://cdn.chorai.example/history/image.png"},"type":"image"}],"content":"Regular body\nNested detail","editor_kind":"blocknote","schema_version":1,"tags":["Design","Merged"],"title":"Regular body"}"#
        let standardDocument = BlockNoteInitialDocument.existingCard(
            contentJSON: standard,
            fallbackMarkdown: "Regular body"
        )
        XCTAssertEqual(standardDocument.profile, .standard)
        var standardSession = BlockNoteEditorBridgeSession(
            document: standardDocument,
            editable: true
        )
        guard case let .initialize(_, initializedJSON, _, _, profile, _) =
            standardSession.navigationFinished().commands.first else {
            return XCTFail("Expected the complete Card initialize command")
        }
        XCTAssertEqual(profile, .standard)
        let initializedRoot = try? Self.object(from: XCTUnwrap(initializedJSON))
        let initializedBlocks = initializedRoot?["blocks"] as? [[String: Any]]
        let initializedImage = initializedBlocks?.last
        let initializedImageProps = initializedImage?["props"] as? [String: Any]
        XCTAssertEqual(initializedBlocks?.count, 2)
        XCTAssertNil(initializedImageProps?["mediaRef"])
        XCTAssertNil(initializedImageProps?["semanticRole"])
        XCTAssertEqual(
            initializedImageProps?["url"] as? String,
            "https://cdn.chorai.example/history/image.png"
        )
        _ = standardSession.receive(.ready(protocolVersion: 3, schemaVersion: 1))
        let standardUpdate = standardSession.receive(.snapshot(
            requestID: "save-complete-card",
            revision: 1,
            contentJSON: try XCTUnwrap(initializedJSON),
            fallbackMarkdown: "Regular body"
        ))
        let standardSnapshot = try? XCTUnwrap(standardUpdate.snapshot)
        let persistedRoot = try? Self.object(
            from: XCTUnwrap(standardSnapshot?.contentJSON)
        )
        let expectedRoot = try? Self.object(from: standard)
        XCTAssertEqual(
            persistedRoot as NSDictionary?,
            expectedRoot as NSDictionary?,
            "The standard runtime projection must round-trip the complete Card semantically"
        )

        var replacementRoot = try XCTUnwrap(initializedRoot)
        var replacementBlocks = try XCTUnwrap(
            replacementRoot["blocks"] as? [[String: Any]]
        )
        var replacementImage = try XCTUnwrap(replacementBlocks.last)
        var replacementProps = try XCTUnwrap(
            replacementImage["props"] as? [String: Any]
        )
        replacementProps["url"] = "https://uploads.chorai.example/staged/replacement.png"
        replacementImage["props"] = replacementProps
        replacementBlocks[replacementBlocks.count - 1] = replacementImage
        replacementRoot["blocks"] = replacementBlocks
        let replacementJSON = String(decoding: try JSONSerialization.data(
            withJSONObject: replacementRoot,
            options: [.sortedKeys]
        ), as: UTF8.self)
        let replacementUpdate = standardSession.receive(.snapshot(
            requestID: "replace-complete-card-image",
            revision: 2,
            contentJSON: replacementJSON,
            fallbackMarkdown: "Regular body"
        ))
        let replacementSnapshot = try XCTUnwrap(replacementUpdate.snapshot)
        let replacementPersistedRoot = try Self.object(
            from: replacementSnapshot.contentJSON
        )
        let replacementPersistedBlocks = try XCTUnwrap(
            replacementPersistedRoot["blocks"] as? [[String: Any]]
        )
        let replacementPersistedImage = try XCTUnwrap(replacementPersistedBlocks.last)
        let replacementPersistedProps = try XCTUnwrap(
            replacementPersistedImage["props"] as? [String: Any]
        )
        XCTAssertNil(
            replacementPersistedProps["mediaRef"],
            "A replacement upload must not retain the prior image authority"
        )
        XCTAssertEqual(
            replacementPersistedProps["url"] as? String,
            "https://uploads.chorai.example/staged/replacement.png"
        )

        let futureEnvelope = #"{"blocks":[{"children":[],"content":[],"id":"blk_future","props":{},"type":"futureBlock"}],"editor_kind":"blocknote","future_contract":"preserve","schema_version":1}"#
        XCTAssertEqual(
            BlockNoteInitialDocument.existingCard(
                contentJSON: futureEnvelope,
                fallbackMarkdown: "Future"
            ).profile,
            .standard,
            "Unknown envelope metadata must remain on the strict fail-closed path"
        )
    }

    func testMergeCommittedEnvelopeGetsRuntimeDefaultsAndRoundTripsLosslessly() throws {
        let committed = #"{"blocks":[{"children":[],"content":[{"styles":{},"text":"Merged body","type":"text"}],"id":"blk_sec_01","props":{},"type":"paragraph"}],"editor_kind":"blocknote","schema_version":1}"#
        var session = BlockNoteEditorBridgeSession(
            document: .init(
                contentJSON: committed,
                fallbackMarkdown: "Merged body",
                profile: .mergeArtifact
            ),
            editable: true
        )

        let initialization = try XCTUnwrap(session.navigationFinished().commands.first)
        guard case let .initialize(_, runtimeJSON, _, _, profile, _) = initialization else {
            return XCTFail("Expected an initialize command")
        }
        XCTAssertEqual(profile, .mergeArtifact)
        let runtimeRoot = try Self.object(from: try XCTUnwrap(runtimeJSON))
        XCTAssertEqual(runtimeRoot["schema_version"] as? Int, 1)
        XCTAssertEqual(runtimeRoot["editor_kind"] as? String, "blocknote")
        let runtimeBlock = try Self.firstBlock(in: runtimeRoot)
        XCTAssertEqual(runtimeBlock["props"] as? [String: String], [
            "backgroundColor": "default",
            "textAlignment": "left",
            "textColor": "default",
        ])

        _ = session.receive(.ready(protocolVersion: 3, schemaVersion: 1))
        let runtimeSnapshot = #"{"blocks":[{"children":[],"content":[{"styles":{},"text":"Edited body","type":"text"}],"id":"blk_sec_01","props":{"backgroundColor":"default","textAlignment":"left","textColor":"default"},"type":"paragraph"}],"editor_kind":"blocknote","schema_version":1}"#
        let update = session.receive(.snapshot(
            requestID: "save-merge-card",
            revision: 1,
            contentJSON: runtimeSnapshot,
            fallbackMarkdown: "Edited body"
        ))
        let snapshot = try XCTUnwrap(update.snapshot)
        let persistedRoot = try Self.object(from: snapshot.contentJSON)
        XCTAssertEqual(Set(persistedRoot.keys), ["blocks", "editor_kind", "schema_version"])
        XCTAssertEqual(persistedRoot["schema_version"] as? Int, 1)
        XCTAssertEqual(persistedRoot["editor_kind"] as? String, "blocknote")
        let persistedBlock = try Self.firstBlock(in: persistedRoot)
        XCTAssertEqual(persistedBlock["props"] as? [String: String], [:])
        let content = try XCTUnwrap(persistedBlock["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["text"] as? String, "Edited body")
    }

    func testNavigationSendsInitializeAndQueuedCommandsWaitForValidReady() {
        var session = BlockNoteEditorBridgeSession(
            document: .init(contentJSON: nil, fallbackMarkdown: "Legacy"),
            editable: true
        )

        XCTAssertTrue(session.request(.focus).commands.isEmpty)
        XCTAssertEqual(
            session.navigationFinished().commands,
            [.initialize(
                protocolVersion: 3,
                documentJSON: nil,
                fallbackMarkdown: "Legacy",
                editable: true,
                profile: .standard
            )]
        )

        let mismatch = session.receive(.ready(protocolVersion: 4, schemaVersion: 1))
        XCTAssertTrue(mismatch.commands.isEmpty)
        XCTAssertFalse(session.state.isBridgeReady)

        XCTAssertEqual(
            session.navigationFinished().commands,
            [.initialize(
                protocolVersion: 3,
                documentJSON: nil,
                fallbackMarkdown: "Legacy",
                editable: true,
                profile: .standard
            )]
        )
        XCTAssertTrue(session.request(.blur).commands.isEmpty)

        let ready = session.receive(.ready(protocolVersion: 3, schemaVersion: 1))
        XCTAssertEqual(ready.commands, [.blur])
        XCTAssertTrue(session.state.isBridgeReady)
    }

    func testNavigationForwardsMergeArtifactProfileWithoutChangingStandardDefault() {
        var session = BlockNoteEditorBridgeSession(
            document: .init(
                contentJSON: "[]",
                fallbackMarkdown: "",
                profile: .mergeArtifact
            ),
            editable: true
        )

        XCTAssertEqual(
            session.navigationFinished().commands,
            [.initialize(
                protocolVersion: 3,
                documentJSON: "[]",
                fallbackMarkdown: "",
                editable: true,
                profile: .mergeArtifact
            )]
        )
    }

    func testReadOnlyReadyDropsQueuedMutationsButAllowsNonMutatingCommands() {
        var session = BlockNoteEditorBridgeSession(
            document: .init(contentJSON: "[]", fallbackMarkdown: ""),
            editable: false
        )
        _ = session.request(.applyFormat(.bold))
        _ = session.request(.addTableRow)
        _ = session.request(.removeTableRow)
        _ = session.request(.focus)
        _ = session.navigationFinished()

        let ready = session.receive(.ready(protocolVersion: 3, schemaVersion: 1))

        XCTAssertEqual(ready.commands, [.focus])
        XCTAssertTrue(ready.events.contains(.bridgeError(code: "read_only")))
        XCTAssertEqual(session.state.availability, .readOnly(reason: "editable_false"))
    }

    func testCompatibilityFailureClearsQueueAndInvalidatesSnapshots() {
        var session = BlockNoteEditorBridgeSession(
            document: .init(contentJSON: "[]", fallbackMarkdown: ""),
            editable: true
        )
        _ = session.request(.applyFormat(.bold))
        _ = session.request(.focus)
        _ = session.request(.requestSnapshot(requestID: "save-queued"))
        _ = session.navigationFinished()

        let blocked = session.receive(.compatibilityBlocked(
            code: "malformed_document",
            details: "Bad document"
        ))

        XCTAssertTrue(blocked.commands.isEmpty)
        XCTAssertEqual(blocked.snapshotFailure, .compatibilityBlocked(code: "malformed_document"))
        XCTAssertFalse(session.state.isBridgeReady)

        XCTAssertTrue(session.request(.applyFormat(.italic)).commands.isEmpty)
        XCTAssertTrue(session.request(.blur).commands.isEmpty)
        XCTAssertEqual(
            session.request(.requestSnapshot(requestID: "save-blocked")).snapshotFailure,
            .compatibilityBlocked(code: "malformed_document")
        )

        _ = session.navigationFinished()
        let recovered = session.receive(.ready(protocolVersion: 3, schemaVersion: 1))
        XCTAssertTrue(recovered.commands.isEmpty)
    }

    func testBridgeFailureClearsAllQueuedCommandsAndRejectsCommandsWhileFailed() {
        var session = BlockNoteEditorBridgeSession(
            document: .init(contentJSON: "[]", fallbackMarkdown: ""),
            editable: true
        )
        _ = session.request(.focus)
        _ = session.request(.undo)
        _ = session.request(.requestSnapshot(requestID: "save-before-failure"))
        _ = session.navigationFinished()

        let failed = session.bridgeFailure(code: "javascript_evaluation_failed")

        XCTAssertEqual(
            failed.snapshotFailure,
            .bridgeFailed(code: "javascript_evaluation_failed")
        )
        XCTAssertTrue(session.request(.blur).commands.isEmpty)
        XCTAssertTrue(session.request(.redo).commands.isEmpty)
        XCTAssertEqual(
            session.request(.requestSnapshot(requestID: "save-after-failure")).snapshotFailure,
            .bridgeFailed(code: "javascript_evaluation_failed")
        )

        _ = session.navigationFinished()
        let recovered = session.receive(.ready(protocolVersion: 3, schemaVersion: 1))
        XCTAssertTrue(recovered.commands.isEmpty)
    }

    @MainActor
    func testReadySubmitsDrainedCommandsBeforeReentrantReadyCallbackCommands() {
        let harness = ReentrantReadyHarness()

        harness.controller.focus()
        _ = harness.session.navigationFinished()
        harness.dispatch(harness.session.receive(.ready(
            protocolVersion: 3,
            schemaVersion: 1
        )))

        XCTAssertEqual(harness.submittedCommands, [.focus, .blur])
    }

    private static func object(from json: String) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
    }

    private static func firstBlock(in root: [String: Any]) throws -> [String: Any] {
        let blocks = try XCTUnwrap(root["blocks"] as? [[String: Any]])
        return try XCTUnwrap(blocks.first)
    }
}

@MainActor
private final class ReentrantReadyHarness {
    let controller = BlockNoteEditorController()
    var session = BlockNoteEditorBridgeSession(
        document: .init(contentJSON: "[]", fallbackMarkdown: ""),
        editable: true
    )
    var submittedCommands: [BlockNoteEditorCommand] = []

    init() {
        controller.attach { [weak self] command in
            guard let self else { return }
            dispatch(session.request(command))
        }
    }

    func dispatch(_ output: BlockNoteBridgeSessionOutput) {
        BlockNoteBridgeOutputDispatcher(
            submitCommand: { [weak self] command in
                self?.submittedCommands.append(command)
            },
            emitEvent: { [weak self] event in
                guard let self else { return }
                if event == .availabilityChanged(.ready) {
                    controller.blur()
                }
            }
        ).dispatch(output)
    }
}
