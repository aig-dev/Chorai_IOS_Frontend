import CoreFlow
import Foundation
import UIKit
import PhotosUI

/// One encoder for native image entry points. UIImage is captured as an immutable
/// value; no UIKit view or mutable store crosses this execution boundary.
final class CardImagePreparation: Sendable {
    enum PreparationError: Error { case encodingFailed }
    static let shared = CardImagePreparation()
    private let queue: OperationQueue
    private let encode: @Sendable (UIImage, CGFloat) -> Data?

    init(encode: @escaping @Sendable (UIImage, CGFloat) -> Data? = { $0.jpegData(compressionQuality: $1) }) {
        self.encode = encode
        queue = OperationQueue()
        queue.name = "app.chorai.image-preparation"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
    }

    func jpeg(_ image: UIImage, quality: CGFloat, filename: String) async throws -> CardEditingImage {
        try Task.checkCancellation()
        let operation = JPEGOperation(image: image, quality: quality, filename: filename, encode: encode)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.install(continuation)
                queue.addOperation(operation)
            }
        } onCancel: {
            operation.cancel()
        }
        try Task.checkCancellation()
        return result
    }
}

/// Operation supplies the synchronous running-slot lifetime. All shared payload
/// and continuation state is protected by the lock; running encoding owns a local
/// image reference until it actually returns, even if its consumer is canceled.
private final class JPEGOperation: Operation, @unchecked Sendable {
    private let stateLock = NSLock()
    private var image: UIImage?
    private var continuation: CheckedContinuation<CardEditingImage, Error>?
    private let quality: CGFloat
    private let filename: String
    private let encode: @Sendable (UIImage, CGFloat) -> Data?

    init(image: UIImage, quality: CGFloat, filename: String, encode: @escaping @Sendable (UIImage, CGFloat) -> Data?) {
        self.image = image
        self.quality = quality
        self.filename = filename
        self.encode = encode
    }

    func install(_ continuation: CheckedContinuation<CardEditingImage, Error>) {
        stateLock.lock()
        let canceled = isCancelled
        if !canceled { self.continuation = continuation }
        stateLock.unlock()
        if canceled { continuation.resume(throwing: CancellationError()) }
    }

    override func cancel() {
        super.cancel()
        stateLock.lock()
        image = nil
        let completion = continuation
        continuation = nil
        stateLock.unlock()
        completion?.resume(throwing: CancellationError())
    }

    override func main() {
        stateLock.lock()
        let source = image
        image = nil
        stateLock.unlock()
        guard !isCancelled, let source else { return }
        let result: Result<CardEditingImage, Error> = autoreleasepool {
            guard let data = encode(source, quality) else {
                return .failure(CardImagePreparation.PreparationError.encodingFailed)
            }
            return .success(CardEditingImage(data: data, filename: filename, mimeType: "image/jpeg"))
        }
        stateLock.lock()
        let completion = continuation
        continuation = nil
        stateLock.unlock()
        completion?.resume(with: result)
    }
}

/// The picker reads only the user's selection. Dismissal or an editor teardown
/// resolves that one request without leaving a callback in the next note.
@MainActor
final class CanvasPhotoPicker: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    private var pending: CheckedContinuation<UIImage?, Error>?
    private weak var picker: PHPickerViewController?
    private var loading: Progress?

    func choose(from owner: UIViewController) async throws -> CardEditingImage? {
        try Task.checkCancellation()
        guard owner.viewIfLoaded?.window != nil, owner.presentedViewController == nil else { throw CancellationError() }
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let sheet = PHPickerViewController(configuration: config)
        picker = sheet
        sheet.delegate = self
        let image = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                owner.present(sheet, animated: true)
                sheet.presentationController?.delegate = self
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
        try Task.checkCancellation()
        guard let image else { return nil }
        return try await CardImagePreparation.shared.jpeg(image, quality: 0.9, filename: "canvas.jpg")
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard self.picker === picker, pending != nil else { return }
        picker.dismiss(animated: true)
        self.picker = nil
        guard let provider = results.first?.itemProvider else { finish(.success(nil)); return }
        loading = provider.loadObject(ofClass: UIImage.self) { [weak self] value, _ in
            let image = value as? UIImage
            Task { @MainActor in
                if let image { self?.finish(.success(image)) }
                else { self?.finish(.failure(CardImagePreparation.PreparationError.encodingFailed)) }
            }
        }
    }

    func presentationControllerDidDismiss(_ controller: UIPresentationController) {
        if controller.presentedViewController === picker { finish(.success(nil)) }
    }

    private func cancel() {
        loading?.cancel()
        picker?.dismiss(animated: false)
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<UIImage?, Error>) {
        loading = nil
        picker = nil
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }
}
