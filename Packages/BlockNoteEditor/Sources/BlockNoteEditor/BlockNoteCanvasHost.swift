#if canImport(UIKit)
import UIKit
import WebKit

/// The editor normally fills the height of the entire note. Move its one web
/// view into a screen-sized surface while keeping the original slot in place.
/// Neither presentation nor the picker owns a second editable document.
@MainActor
final class BlockNoteCanvasHost: UIView, WKScriptMessageHandlerWithReply {
    private static let handler = "blockNoteCanvas"
    private let web: WKWebView
    private let canEdit: @MainActor () -> Bool
    private let pickPhoto: BlockNoteCanvasPhotoPicker?
    private var surface: UIView?
    private var selection: Task<URL?, Error>?
    private weak var presenter: UIViewController?
    private var active = true

    init(web: WKWebView, canEdit: @escaping @MainActor () -> Bool, pick: BlockNoteCanvasPhotoPicker?) {
        self.web = web
        self.canEdit = canEdit
        self.pickPhoto = pick
        super.init(frame: .zero)
        attach()
        web.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: Self.handler)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func attach() {
        web.translatesAutoresizingMaskIntoConstraints = true
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.frame = bounds
        addSubview(web)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { close() }
    }

    func detach() {
        active = false
        close()
        web.configuration.userContentController.removeScriptMessageHandler(forName: Self.handler, contentWorld: .page)
    }

    private func open() throws -> String {
        guard surface == nil, let window, var owner = window.rootViewController else { throw CancellationError() }
        while let presented = owner.presentedViewController { owner = presented }
        guard !owner.isBeingDismissed, isDescendant(of: owner.view) else { throw CancellationError() }
        let panel = UIView(frame: owner.view.bounds)
        panel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.backgroundColor = .systemBackground
        panel.accessibilityViewIsModal = true
        owner.view.addSubview(panel)
        surface = panel
        presenter = owner
        web.endEditing(true)
        panel.addSubview(web)
        web.translatesAutoresizingMaskIntoConstraints = false
        let safe = panel.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: safe.leadingAnchor), web.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            web.topAnchor.constraint(equalTo: safe.topAnchor), web.bottomAnchor.constraint(equalTo: safe.bottomAnchor)
        ])
        panel.layoutIfNeeded()
        UIAccessibility.post(notification: .screenChanged, argument: web)
        guard canEdit() else { return "read" }
        return pickPhoto == nil ? "edit" : "photos"
    }

    private func close() {
        guard let surface else { return }
        selection?.cancel()
        selection = nil
        presenter = nil
        self.surface = nil
        web.removeFromSuperview()
        attach()
        surface.removeFromSuperview()
        if window != nil { UIAccessibility.post(notification: .screenChanged, argument: web) }
    }

    // This UI channel accepts only three actions from the bundled main frame.
    // Bytes, identifiers and target objects cannot be supplied by JavaScript.
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        do { return (try await respond(to: message), nil) }
        catch { return (nil, "unavailable") }
    }

    private func respond(to message: WKScriptMessage) async throws -> String? {
        guard active, message.frameInfo.isMainFrame, message.webView === web,
              message.name == Self.handler, let action = message.body as? String else { throw CancellationError() }
        switch action {
        case "open":
            return try open()
        case "close":
            close()
            return nil
        case "photo":
            guard let presenter, let surface, canEdit(), let pickPhoto,
                  selection == nil, presenter.presentedViewController == nil else { throw CancellationError() }
            let request = Task { try await pickPhoto(presenter) }
            selection = request
            defer { if self.surface === surface { selection = nil } }
            let url = try await request.value
            guard !request.isCancelled, active, self.surface === surface, canEdit() else { throw CancellationError() }
            return url?.absoluteString
        default: throw CancellationError()
        }
    }
}

public typealias BlockNoteCanvasPhotoPicker = @MainActor (UIViewController) async throws -> URL?
#endif
