import Combine
import Foundation

public enum VoiceNoteReadiness: Sendable { case unavailable, needsDownload, ready }

@MainActor
public protocol VoiceNoteSource: AnyObject {
    func readiness() async -> VoiceNoteReadiness
    func install() async throws
    func microphonePermission() async -> Bool
    func start(finalText: @escaping @MainActor (String) -> Void,
               interrupted: @escaping @MainActor () -> Void) async throws
    func finish() async throws
    func cancel()
}

/// One user-initiated recording. Only finalized text can cross into the editor.
@MainActor
public final class VoiceNoteSession: ObservableObject {
    public enum Failure: Equatable { case unsupported, preparation, microphone, silence, interrupted }
    public enum Phase: Equatable {
        case idle, checking, needsDownload, downloading, starting, recording, finishing, ready, failed(Failure)
    }
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var text = ""
    private let source: any VoiceNoteSource
    private let limit: Duration
    private let authorized: @MainActor () -> Bool
    // Keep an interrupted take available for Use text if a new recording is silent.
    private var retryFragment = ""
    private var turn: UUID?
    private var timer: Task<Void, Never>?

    public init(source: any VoiceNoteSource, limit: Duration = .seconds(60),
                authorized: @escaping @MainActor () -> Bool) {
        self.source = source
        self.limit = limit
        self.authorized = authorized
    }

    public func start(prepareModel: Bool = false) async {
        switch phase {
        case .idle, .failed, .needsDownload: break
        default: return
        }
        let id = UUID()
        turn = id
        guard current(id) else { return }
        phase = .checking
        do {
            var status = await source.readiness()
            guard current(id) else { return }
            if status == .needsDownload, prepareModel {
                phase = .downloading
                try await source.install()
                guard current(id) else { return }
                status = await source.readiness()
                guard current(id) else { return }
            }
            switch status {
            case .unavailable: return fail(.unsupported)
            case .needsDownload:
                if prepareModel { return fail(.preparation) }
                turn = nil
                phase = .needsDownload
                return
            case .ready: break
            }
            phase = .starting
            let allowed = await source.microphonePermission()
            guard current(id) else { return }
            guard allowed else { return fail(.microphone) }
            retryFragment = text
            text = ""
            try await source.start(finalText: { [weak self] segment in
                guard let self, self.current(id) else { return }
                self.text += segment
            }, interrupted: { [weak self] in
                guard let self, self.current(id) else { return }
                self.fail(.interrupted)
            })
            guard current(id) else { return }
            phase = .recording
            timer = Task { [weak self, limit] in
                do { try await Task.sleep(for: limit) } catch { return }
                guard let self, self.current(id) else { return }
                self.timer = nil
                await self.stop()
            }
        } catch {
            if current(id) { fail(phase == .downloading ? .preparation : .interrupted) }
        }
    }

    public func stop() async {
        guard phase == .recording, let id = turn, current(id) else { return }
        phase = .finishing
        timer?.cancel()
        timer = nil
        do {
            try await source.finish()
            guard current(id) else { return }
            turn = nil
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return fail(.silence) }
            retryFragment = ""
            phase = .ready
        } catch {
            if current(id) { fail(.interrupted) }
        }
    }

    public func interrupt() {
        if turn != nil { fail(.interrupted) }
    }

    public func cancel() {
        end()
        retryFragment = ""
        text = ""
        phase = .idle
    }

    public func takeText() -> String? {
        guard authorized() else { cancel(); return nil }
        switch phase {
        case .ready, .failed:
            let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !result.isEmpty else { return nil }
            text = ""
            phase = .idle
            return result
        default: return nil
        }
    }

    private func current(_ id: UUID) -> Bool {
        guard turn == id else { return false }
        guard authorized(), !Task.isCancelled else { cancel(); return false }
        return true
    }

    private func fail(_ reason: Failure) {
        end()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = retryFragment }
        retryFragment = ""
        phase = .failed(reason)
    }

    private func end() {
        turn = nil
        timer?.cancel()
        timer = nil
        source.cancel()
    }
}
