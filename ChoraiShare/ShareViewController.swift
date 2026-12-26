import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let sheet = CaptureSheet(context: extensionContext)
        let host = UIHostingController(rootView: sheet)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }
}

private struct CaptureSheet: View {
    let context: NSExtensionContext?
    private let inbox = SharedCaptureInbox.appGroup()
    @State private var session: SharedCaptureInbox.Session?
    @State private var draft = SharedCapture(quote: "", source: "", thought: "")
    @State private var loading = true
    @State private var saving = false
    @State private var issue: String?
    @State private var canEdit = false
    @State private var showsQuote = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if loading { ProgressView().frame(maxWidth: .infinity) }
                    if canEdit {
                        Label("Only me", systemImage: "lock").font(.footnote).foregroundStyle(.secondary)
                        TextField("Your thought (optional)", text: $draft.thought, axis: .vertical)
                            .lineLimit(2...).font(.body).accessibilityIdentifier("capture.thought")
                        if showsQuote || draft.source.isEmpty {
                            Divider()
                            TextField("Shared text", text: $draft.quote, axis: .vertical)
                                .lineLimit(1...).foregroundStyle(.secondary)
                                .accessibilityIdentifier("capture.quote")
                        }
                        Divider()
                        TextField("Source link", text: $draft.source, axis: .vertical)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(.callout).foregroundStyle(.tint).frame(minHeight: 44)
                            .accessibilityIdentifier("capture.source")
                    }
                    if let issue { Text(issue).font(.callout).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(22)
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(saving)
            .navigationTitle("Chorai")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        context?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                    }
                    .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!canEdit || saving || session == nil)
                        .accessibilityIdentifier("capture.save")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task { await load() }
    }

    private func load() async {
        defer { loading = false }
        guard let inbox, let active = try? await inbox.current() else {
            issue = "Open Chorai and sign in before sharing."
            return
        }
        session = active
        var text: String?
        var link: String?
        let items = context?.inputItems as? [NSExtensionItem] ?? []
        for item in items {
            for provider in item.attachments ?? [] {
                if link == nil, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    link = await value(provider, type: .url)
                }
                if text == nil, provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    text = await value(provider, type: .plainText)
                }
            }
            if text == nil { text = item.attributedContentText?.string }
        }
        draft = .received(text: text, url: link)
        if draft.plainText.isEmpty {
            issue = "Share text or a web link to save it in Chorai."
            return
        }
        if let link, draft.source != link || (text != nil && text != link && draft.quote != text) {
            issue = "Check the text and link. Sensitive details may have been removed."
        } else if let text, text != draft.quote && text != draft.source {
            issue = "Review the shared text before saving."
        }
        showsQuote = !draft.quote.isEmpty
        canEdit = true
    }

    private func value(_ provider: NSItemProvider, type: UTType) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                let text = (item as? URL)?.absoluteString ?? (item as? String)
                    ?? (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
                continuation.resume(returning: text)
            }
        }
    }

    private func save() {
        guard let inbox, let session, !saving else { return }
        saving = true
        Task {
            do {
                let checked = try draft.validated()
                if checked.source != draft.source.trimmingCharacters(in: .whitespacesAndNewlines)
                    || checked.quote != draft.quote.trimmingCharacters(in: .whitespacesAndNewlines)
                    || checked.thought != draft.thought.trimmingCharacters(in: .whitespacesAndNewlines) {
                    draft = checked
                    issue = "Sensitive link details removed. Check the text and save again."
                    saving = false
                    return
                }
                try await inbox.enqueue(checked, for: session)
                context?.completeRequest(returningItems: nil)
                return
            } catch SharedCaptureError.sessionChanged {
                issue = "The account changed. Open Chorai and share again."
                self.session = nil
            } catch SharedCaptureError.invalidSource {
                issue = "Use an http or https link."
            } catch SharedCaptureError.tooLong {
                issue = "Shorten the note to 10,000 characters."
            } catch SharedCaptureError.empty {
                issue = "Add shared text or a web link."
            } catch {
                issue = "Couldn’t save on this iPhone. Please try again."
            }
            saving = false
        }
    }
}
