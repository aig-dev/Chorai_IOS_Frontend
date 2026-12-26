import Foundation

public enum NoteSyncPayload {
    /// M1 publishes only the text subset. The original document stays intact
    /// in the store when a block needs a later synchronization capability.
    public static func requireTextOnly(_ body: OfflineNoteBody) throws {
        try requireSupportedDocument(body, includeImages: false)
    }

    static func requireSupportedDocument(_ body: OfflineNoteBody, includeImages: Bool) throws {
        var supported: Set<String> = ["paragraph", "heading", "bulletListItem", "numberedListItem", "checkListItem", "quote", "codeBlock"]
        if includeImages { supported.insert("image") }
        func check(_ blocks: [[String: Any]]) throws {
            for block in blocks {
                guard let type = block["type"] as? String,
                      supported.contains(type) || (includeImages && supportsTool(type, block: block))
                else { throw NoteSyncFailure.unsupportedDocument }
                if let children = block["children"] as? [[String: Any]] { try check(children) }
            }
        }
        guard let blocks = try documentObject(body)["blocks"] as? [[String: Any]] else { throw NoteSyncFailure.unsupportedDocument }
        try check(blocks)
    }

    // Only protocol 3 can carry the current tool blocks. This checks the
    // supported representation and on-device references without re-encoding
    // opaque strings. The server still validates the full grammar and ownership.
    private static func supportsTool(_ type: String, block: [String: Any]) -> Bool {
        guard Set(block.keys).isSubset(of: ["id", "type", "props", "content", "children"]),
              block["children"] == nil || (block["children"] as? [Any])?.isEmpty == true,
              let props = (block["props"] ?? [:]) as? [String: String] else { return false }
        if type == "table" {
            guard props.keys.allSatisfy({ $0 == "textColor" }), let table = block["content"] as? [String: Any],
                  table["type"] as? String == "tableContent",
                  Set(table.keys).isSubset(of: ["type", "columnWidths", "rows", "headerCols", "headerRows"]),
                  let columns = table["columnWidths"] as? [Any], (1...20).contains(columns.count),
                  let rows = table["rows"] as? [[String: Any]], (1...200).contains(rows.count) else { return false }
            return rows.allSatisfy { ($0["cells"] as? [[String: Any]])?.count == columns.count }
        }
        guard block["content"] == nil || (block["content"] as? [Any])?.isEmpty == true else { return false }
        switch type {
        case "mindmap":
            guard props.allSatisfy({ ["graphData", "fallbackText", "updatedAt"].contains($0.key) ||
                      ($0.value.isEmpty && ["graphId", "pendingGraphKey", "snapshotUrl", "versionToken", "legacyAssetId"].contains($0.key)) }),
                  let raw = props["graphData"], raw.unicodeScalars.count <= 131_072,
                  let graph = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  Set(graph.keys).isSubset(of: ["nodes", "edges", "viewport", "layout"]),
                  let nodes = graph["nodes"] as? [[String: Any]], (1...200).contains(nodes.count),
                  graph["edges"] is [[String: Any]], graph["viewport"] is [String: Any] else { return false }
            return true
        case "canvas":
            guard props.allSatisfy({ ["sceneData", "updatedAt"].contains($0.key) ||
                      ($0.value.isEmpty && ["assetId", "snapshotUrl"].contains($0.key)) }),
                  let objects = canvasScene(props["sceneData"])?.objects else { return false }
            return objects.allSatisfy { object in
                switch object["type"] as? String {
                case "card", "text": return true
                case "image":
                    if let id = object["blockId"] as? String {
                        return !id.isEmpty && object["mediaRef"] == nil &&
                            Set(object.keys).isSubset(of: ["type", "x", "y", "id", "blockId"])
                    }
                    return canvasImageRef(object) != nil
                default: return false
                }
            }
        default: return false
        }
    }

    private static func canvasScene(_ raw: String?) -> (scene: [String: Any], objects: [[String: Any]])? {
        guard let raw, raw.unicodeScalars.count <= 524_288,
              let scene = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              scene["version"] as? Int == 1, scene["strokes"] is [Any],
              Set(scene.keys).isSubset(of: ["version", "strokes", "objects", "connections", "updatedAt", "viewport"]),
              let objects = (scene["objects"] ?? []) as? [[String: Any]], objects.count <= 128 else { return nil }
        return (scene, objects)
    }

    private static func canvasImageRef(_ object: [String: Any]) -> String? {
        guard object["type"] as? String == "image",
              Set(object.keys).isSubset(of: ["type", "x", "y", "id", "mediaRef"]),
              let ref = object["mediaRef"] as? String,
              ref.range(of: #"\Amed_[0-9a-f]{16}\z"#, options: .regularExpression) != nil ||
              (ref.hasPrefix("local-note-attachment:") && UUID(uuidString: String(ref.dropFirst("local-note-attachment:".count))) != nil)
        else { return nil }
        return ref
    }

    public static func localMediaRef(uploadID: String) -> String { "local-note-attachment:" + uploadID }

    /// The embedded editor inserts display URLs. Bind an app-local preview to
    /// an already retained attachment before acknowledging the local body.
    /// An unsupported document is kept verbatim; this is not a schema migration.
    static func retainingPreviewIdentities(body: OfflineNoteBody, attachments: [NoteLocalAttachment], assetID: String? = nil) throws -> OfflineNoteBody {
        guard let raw = body.contentJSON, let data = raw.data(using: .utf8),
              let original = try? JSONSerialization.jsonObject(with: data),
              let document = try? documentObject(body) else { return body }
        var changed = false
        let result = try transformImages(document) { props in
            if let ref = props["mediaRef"] as? String, ref.hasPrefix("local-note-attachment:"),
               !attachments.contains(where: { localMediaRef(uploadID: $0.uploadID) == ref }) {
                throw NoteLocalStoreError.invalidAttachment
            }
            var value = props
            for key in ["url", "src"] {
                guard let address = props[key] as? String, let url = URL(string: address), url.scheme?.lowercased() == NoteAttachmentFiles.previewScheme else { continue }
                let id = try NoteAttachmentFiles.previewUploadID(url)
                let localRef = localMediaRef(uploadID: id)
                let ref = value["mediaRef"] as? String ?? value["media_ref"] as? String
                if let ref, let assetID, id == NoteAttachmentFiles.downloadID(assetID: assetID, mediaRef: ref) { continue }
                guard let attachment = attachments.first(where: { $0.uploadID == id }) else { throw NoteLocalStoreError.invalidAttachment }
                guard ref == nil || ref == localRef || ref == attachment.mediaRef else { throw NoteLocalStoreError.invalidAttachment }
                if ref == nil { value["mediaRef"] = localRef; changed = true }
            }
            return value
        }
        guard changed else { return body }
        // The native editor emits a block array. Keep that shape locally while
        // binding its preview URLs to this note's already-persisted attachments.
        let output: Any
        if original is [Any] {
            guard let blocks = result["blocks"] else { throw NoteLocalStoreError.invalidAttachment }
            output = blocks
        } else { output = result }
        let encoded = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
        return OfflineNoteBody(title: body.title, content: body.content, contentJSON: String(decoding: encoded, as: UTF8.self), tags: body.tags)
    }

    /// Only direct photo objects count. A blockId points to a separate image
    /// block and must never be interpreted as a media or filesystem locator.
    public static func imageReferences(_ body: OfflineNoteBody) throws -> Set<String> {
        var refs = Set<String>()
        func collect(_ blocks: [[String: Any]]) {
            for block in blocks {
                let props = block["props"] as? [String: Any]
                switch block["type"] as? String {
                case "image":
                    if let ref = props?["mediaRef"] as? String ?? props?["media_ref"] as? String {
                        refs.insert(ref)
                    }
                case "canvas":
                    if let objects = canvasScene(props?["sceneData"] as? String)?.objects {
                        refs.formUnion(objects.compactMap(canvasImageRef))
                    }
                default: break
                }
                if let children = block["children"] as? [[String: Any]] { collect(children) }
            }
        }
        if let blocks = try documentObject(body)["blocks"] as? [[String: Any]] { collect(blocks) }
        return refs
    }

    public static func hasUndownloadedImages(_ note: OfflineNote) -> Bool {
        let refs = (try? imageReferences(note.body)) ?? []
        return refs.contains { ref in
            !note.attachments.contains { localMediaRef(uploadID: $0.uploadID) == ref || $0.mediaRef == ref }
        }
    }

    public static func operation(for note: OfflineNote, operationID: String) throws -> NotePendingOperation? {
        if let pending = note.pendingOperation { return pending }
        let kind: NotePendingOperation.Kind
        if note.serverAssetID == nil {
            guard note.desiredLifecycle == .active else { return nil }
            // Retaining an image may create this placeholder before the editor
            // has inserted its reference. Only a saved body may publish it.
            guard note.bodyRevision > 1 || note.body != OfflineNoteBody(content: "") else { return nil }
            kind = .create
        } else if note.desiredLifecycle != note.confirmedLifecycle {
            kind = note.desiredLifecycle == .trashed ? .delete : .restore
        } else {
            guard note.desiredLifecycle == .active && note.hasUnacknowledgedBody else { return nil }
            kind = .update
        }
        var payload: [String: Any] = [:]
        let bodyOperation = kind == .create || kind == .update
        let attachments = bodyOperation ? try referencedAttachments(body: note.body, attachments: note.attachments) : []
        if bodyOperation {
            let document = try remoteDocument(body: note.body, attachments: attachments, assetID: note.serverAssetID)
            payload = ["content": try remoteContent(note.body.content, attachments: attachments), "content_json": document, "tags": note.body.tags]
            if let title = note.body.title { payload["title"] = title }
            if kind == .create { payload["is_public"] = false }
        }
        if kind != .create {
            guard let token = note.baseSyncToken, !token.isEmpty else { throw NoteSyncFailure.invalidResponse }
            payload["base_sync_token"] = token
        }
        let references = bodyOperation ? try imageReferences(note.body) : []
        // Downloaded images already have cloud authority. They are not new
        // uploads and must never enter an expired-upload recovery request.
        let uploads = attachments.filter { references.contains(localMediaRef(uploadID: $0.uploadID)) }
        return NotePendingOperation(operationID: operationID, kind: kind, serverAssetID: note.serverAssetID,
            bodyRevision: bodyOperation ? note.bodyRevision : nil, lifecycle: note.desiredLifecycle,
            baseSyncToken: note.baseSyncToken, requestBody: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
            attachments: uploads)
    }

    /// Retained files can outlive a removed block or an earlier frozen request.
    /// Only current image occurrences authorize a new upload or recovery set.
    static func referencedAttachments(body: OfflineNoteBody, attachments: [NoteLocalAttachment]) throws -> [NoteLocalAttachment] {
        let references = try imageReferences(body)
        let used = attachments.filter {
            references.contains(localMediaRef(uploadID: $0.uploadID)) || $0.mediaRef.map(references.contains) == true
        }
        let available = Set(used.map { localMediaRef(uploadID: $0.uploadID) })
        guard references.filter({ $0.hasPrefix("local-note-attachment:") }).allSatisfy(available.contains) else {
            throw NoteLocalStoreError.invalidAttachment
        }
        return used
    }

    /// Rewrite only local image references. Unknown structure/fields survive
    /// intact and are either accepted or explicitly rejected by the server.
    static func remoteDocument(body: OfflineNoteBody, attachments: [NoteLocalAttachment], assetID: String? = nil) throws -> String {
        var document = try documentObject(body)
        var mapping: [String: String?] = [:]
        var identities = Set<String>()
        for attachment in attachments {
            guard identities.insert(attachment.uploadID).inserted else { throw NoteLocalStoreError.invalidAttachment }
            mapping[localMediaRef(uploadID: attachment.uploadID)] = .some(attachment.mediaRef)
        }
        document = try transformImages(document) { props in
            var result = props
            let ref = props["mediaRef"] as? String ?? props["media_ref"] as? String
            for key in ["url", "src"] {
                guard let address = result[key] as? String, let url = URL(string: address), url.scheme?.lowercased() == NoteAttachmentFiles.previewScheme else { continue }
                let id = try NoteAttachmentFiles.previewUploadID(url)
                if let ref, let assetID, id == NoteAttachmentFiles.downloadID(assetID: assetID, mediaRef: ref) {
                    result.removeValue(forKey: key); continue
                }
                guard let attachment = attachments.first(where: { $0.uploadID == id }),
                      ref == localMediaRef(uploadID: id) || ref != nil && ref == attachment.mediaRef else { throw NoteLocalStoreError.invalidAttachment }
                result.removeValue(forKey: key)
            }
            if let ref, ref.hasPrefix("local-note-attachment:") {
                guard let mapped = mapping[ref] ?? nil, !mapped.isEmpty else { throw NoteLocalStoreError.invalidAttachment }
                result["mediaRef"] = mapped
                if props["media_ref"] != nil { result["media_ref"] = mapped }
                // This URL is a local preview, not a second media identity.
                if let url = result["url"] as? String, url.hasPrefix("file:") || url.hasPrefix("data:") || url.hasPrefix("local-note-attachment:") {
                    result.removeValue(forKey: "url")
                }
            }
            for key in ["url", "src"] {
                if let value = result[key] as? String, value.hasPrefix("file:") || value.hasPrefix("data:") || value.hasPrefix("local-note-attachment:") {
                    throw NoteLocalStoreError.invalidAttachment
                }
            }
            return result
        }
        if let content = document["content"] as? String {
            document["content"] = try remoteContent(content, attachments: attachments)
        }
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        guard let value = String(data: data, encoding: .utf8) else { throw NoteSyncFailure.unsupportedDocument }
        return value
    }

    // Native Markdown export repeats image display URLs alongside the
    // canonical blocks. Keep captions in that auxiliary text; cloud identity
    // belongs to each image block's mediaRef, never its local preview address.
    private static func remoteContent(_ content: String, attachments: [NoteLocalAttachment]) throws -> String {
        var result = content
        for attachment in attachments {
            let url = try NoteAttachmentFiles.previewURL(uploadID: attachment.uploadID).absoluteString
            let pattern = #"!\[([^\]]*)\]\("# + NSRegularExpression.escapedPattern(for: url) + #"\)"#
            result = result.replacingOccurrences(of: pattern, with: "$1", options: .regularExpression)
        }
        return result
    }

    /// A first save can beat WebKit initialization. Start from the same
    /// literal block as the initialText bridge so reopening never reparses
    /// spoken punctuation as markup or replaces the paragraph's identity.
    public static func initialTextJSON(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let block = textParagraph(text, props: [
            "backgroundColor": "default", "textColor": "default", "textAlignment": "left"
        ])
        guard let data = try? JSONSerialization.data(withJSONObject: [block], options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func textParagraph(_ text: String, props: [String: String] = [:]) -> [String: Any] {
        ["id": "offline-text", "type": "paragraph", "props": props, "children": [],
         "content": [["type": "text", "text": text, "styles": [:]]]]
    }

    static func documentObject(_ body: OfflineNoteBody) throws -> [String: Any] {
        if let raw = body.contentJSON, !raw.isEmpty {
            guard let bytes = raw.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: bytes) else { throw NoteSyncFailure.unsupportedDocument }
            if let document = value as? [String: Any] { return document }
            if let blocks = value as? [[String: Any]] {
                return ["schema_version": 1, "editor_kind": "blocknote", "tags": body.tags, "blocks": blocks]
            }
            throw NoteSyncFailure.unsupportedDocument
        }
        return ["schema_version": 1, "editor_kind": "blocknote", "tags": body.tags, "blocks": [textParagraph(body.content)]]
    }

    static func transformImages(_ document: [String: Any], _ change: ([String: Any]) throws -> [String: Any]) throws -> [String: Any] {
        func blocks(_ values: [[String: Any]]) throws -> [[String: Any]] {
            try values.map { value in
                var result = value
                if value["type"] as? String == "image", let props = value["props"] as? [String: Any] { result["props"] = try change(props) }
                if value["type"] as? String == "canvas", var props = value["props"] as? [String: Any],
                   var canvas = canvasScene(props["sceneData"] as? String) {
                    // A retained upload is referenced in the scene, never via a
                    // second inline block. Reuse the same mapping for sync and
                    // conflict copies. Untouched scenes stay byte-for-byte intact.
                    var changed = false
                    for i in canvas.objects.indices {
                        guard let ref = canvasImageRef(canvas.objects[i]) else { continue }
                        let replacement = try change(["mediaRef": ref])
                        guard let mapped = replacement["mediaRef"] as? String, mapped != ref else { continue }
                        canvas.objects[i]["mediaRef"] = mapped
                        guard canvasImageRef(canvas.objects[i]) == mapped else { throw NoteLocalStoreError.invalidAttachment }
                        changed = true
                    }
                    if changed {
                        canvas.scene["objects"] = canvas.objects
                        let data = try JSONSerialization.data(withJSONObject: canvas.scene, options: [.sortedKeys, .withoutEscapingSlashes])
                        props["sceneData"] = String(decoding: data, as: UTF8.self)
                        result["props"] = props
                    }
                }
                if let children = value["children"] as? [[String: Any]] { result["children"] = try blocks(children) }
                return result
            }
        }
        var result = document
        if let values = document["blocks"] as? [[String: Any]] { result["blocks"] = try blocks(values) }
        return result
    }
}
