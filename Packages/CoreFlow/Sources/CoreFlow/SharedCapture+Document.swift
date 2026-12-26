import Foundation

extension SharedCapture {
    func noteBody() throws -> OfflineNoteBody {
        let capture = try validated()
        var blocks: [[String: Any]] = []
        func append(_ value: String, type: String = "paragraph", link: Bool = false) {
            guard !value.isEmpty else { return }
            let text: [String: Any] = ["type": "text", "text": value, "styles": [:]]
            let inline: [String: Any] = link ? ["type": "link", "href": value, "content": [text]] : text
            blocks.append(["id": "\(id.uuidString)-\(blocks.count)", "type": type,
                           "content": [inline], "children": [], "props": [:]])
        }
        append(capture.thought)
        append(capture.quote, type: "quote")
        append(capture.source, link: true)
        let data = try JSONSerialization.data(withJSONObject: blocks, options: [.sortedKeys, .withoutEscapingSlashes])
        return OfflineNoteBody(content: capture.plainText, contentJSON: String(decoding: data, as: UTF8.self))
    }
}
