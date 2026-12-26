import AVFAudio
import CoreFlow
import Speech
import SwiftUI
import os

@available(iOS 26.0, *)
actor VoicePCMConverter {
    private let converter: AVAudioConverter

    init(input: AVAudioFormat, output: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: input, to: output) else { throw VoiceInputError.audio }
        converter.primeMethod = .none
        self.converter = converter
    }

    func convert(_ input: AnalyzerInput) throws -> AnalyzerInput {
        let target = converter.outputFormat
        let capacity = ceil(Double(input.buffer.frameLength) * target.sampleRate / converter.inputFormat.sampleRate)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity) + 16)
        else { throw VoiceInputError.audio }
        let available = OSAllocatedUnfairLock(initialState: true)
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, state in
            let first = available.withLock { value in
                defer { value = false }
                return value
            }
            state.pointee = first ? .haveData : .noDataNow
            return first ? input.buffer : nil
        }
        guard status != .error, failure == nil, output.frameLength > 0 else { throw VoiceInputError.audio }
        return AnalyzerInput(buffer: output)
    }
}

private enum VoiceInputError: Error { case audio, model }

@available(iOS 26.0, *)
@MainActor
final class AppleVoiceNoteSource: VoiceNoteSource {
    private var module: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var engine: AVAudioEngine?
    private var audio: AsyncThrowingStream<AnalyzerInput, Error>.Continuation?
    private var results: Task<Void, Error>?
    private var activeID: UUID?
    private var ownsMicrophone = false

    func readiness() async -> VoiceNoteReadiness {
        let preferred = Locale.preferredLanguages.first.map { Locale(identifier: $0) } ?? .current
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) else { return .unavailable }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        self.module = module
        switch await AssetInventory.status(forModules: [module]) {
        case .unsupported: return .unavailable
        case .installed: return .ready
        case .downloading, .supported: return .needsDownload
        @unknown default: return .unavailable
        }
    }

    func install() async throws {
        guard let module else { throw VoiceInputError.model }
        try await AssetInventory.assetInstallationRequest(supporting: [module])?.downloadAndInstall()
    }

    func microphonePermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func start(finalText: @escaping @MainActor (String) -> Void,
               interrupted: @escaping @MainActor () -> Void) async throws {
        guard let module else { throw VoiceInputError.model }
        let id = UUID()
        activeID = id
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw VoiceInputError.model
        }
        try await analyzer.prepareToAnalyze(in: format)
        guard activeID == id, !Task.isCancelled else { throw CancellationError() }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        ownsMicrophone = true
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let hardware = node.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else { throw VoiceInputError.audio }
        let converter = try VoicePCMConverter(input: hardware, output: format)
        let pipe = AsyncThrowingStream<AnalyzerInput, Error>.makeStream(bufferingPolicy: .bufferingOldest(32))
        audio = pipe.continuation
        results = Task { @MainActor [weak self] in
            do {
                for try await result in module.results {
                    guard self?.activeID == id else { return }
                    if result.isFinal { finalText(String(result.text.characters)) }
                }
            } catch {
                if self?.activeID == id { interrupted() }
                throw error
            }
        }
        try await analyzer.start(inputSequence: pipe.stream.map { try await converter.convert($0) })
        guard activeID == id, !Task.isCancelled else { throw CancellationError() }
        self.engine = engine
        node.installTap(onBus: 0, bufferSize: 2048, format: hardware, block: Self.tap(pipe.continuation))
        engine.prepare()
        try engine.start()
    }

    // Keep the realtime tap off the main actor. Buffer conversion is serialized downstream.
    nonisolated private static func tap(
        _ audio: AsyncThrowingStream<AnalyzerInput, Error>.Continuation
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            if case .dropped = audio.yield(AnalyzerInput(buffer: buffer)) {
                audio.finish(throwing: VoiceInputError.audio)
            }
        }
    }

    func finish() async throws {
        let id = activeID
        let task = results
        stopMicrophone()
        guard let analyzer else { throw VoiceInputError.audio }
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        try await task?.value
        guard activeID == id else { throw CancellationError() }
        activeID = nil
        self.analyzer = nil
        results = nil
        module = nil
    }

    func cancel() {
        activeID = nil
        stopMicrophone()
        results?.cancel()
        results = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        module = nil
    }

    private func stopMicrophone() {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        audio?.finish()
        audio = nil
        if ownsMicrophone {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsMicrophone = false
        }
    }
}

@available(iOS 26.0, *)
struct VoiceNoteButton: View {
    let create: (String) -> Void
    var makeSource: @MainActor () -> any VoiceNoteSource = {
        #if DEBUG && targetEnvironment(simulator)
        let process = ProcessInfo.processInfo
        if process.environment["CHORAI_UI_TEST"] == "1", process.arguments.contains("--ui-test-voice-restart") {
            return FixtureVoiceSource("voice-restart")
        }
        #endif
        return AppleVoiceNoteSource()
    }
    var permission: @MainActor () -> (@MainActor () -> Bool) = {
        let auth = AuthManager.shared
        let scope = auth.currentNoteScope
        let session = auth.sessionGeneration
        return {
            scope != nil && auth.sessionGeneration == session && auth.currentNoteScope == scope && auth.canOpenLocalNotes
        }
    }

    private struct Recording: Identifiable {
        let id = UUID()
        let authorized: @MainActor () -> Bool
    }
    @State private var presented: Recording?
    @State private var handoff: (Recording, String)?

    var body: some View {
        let delivery = $handoff
        Button {
            let check = permission()
            guard check() else { return }
            presented = Recording(authorized: check)
        } label: {
            Image(systemName: "mic").font(.body.weight(.medium)).frame(width: 52, height: 52)
        }
        .choraiGlassButton()
        .accessibilityLabel("Voice note")
        .accessibilityHint("Transcribe up to one minute on this iPhone")
        .accessibilityIdentifier("note.voice")
        .sheet(item: $presented, onDismiss: {
            defer { delivery.wrappedValue = nil }
            if let (recording, text) = delivery.wrappedValue, recording.authorized() { create(text) }
        }) { recording in
            VoiceSheet(source: makeSource(), authorized: recording.authorized) { text in
                delivery.wrappedValue = (recording, text)
                presented = nil
            }
            .presentationDetents([.medium, .large])
        }
    }
}

@available(iOS 26.0, *)
private struct VoiceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session: VoiceNoteSession
    @State private var started = Date()
    private let authorized: @MainActor () -> Bool
    private let complete: (String) -> Void

    init(source: any VoiceNoteSource, authorized: @escaping @MainActor () -> Bool,
         complete: @escaping (String) -> Void) {
        _session = StateObject(wrappedValue: VoiceNoteSession(source: source, authorized: authorized))
        self.authorized = authorized
        self.complete = complete
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if !session.text.isEmpty {
                        Text(session.text).font(.body).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    controls
                    Text("On this iPhone · Up to 1 minute").font(.footnote).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(24)
            }
            .navigationTitle("Voice note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { session.cancel(); dismiss() }
                        .accessibilityIdentifier("voice.cancel")
                }
            }
        }
        .task {
            guard authorized() else { dismiss(); return }
            await session.start()
            if !authorized() { dismiss() }
        }
        .onChange(of: session.phase) { phase in
            if phase == .recording { started = Date() }
            if phase == .ready, let text = session.takeText() { complete(text) }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background || (phase == .inactive && session.phase == .recording) { session.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cardReadSessionDidChange)) { _ in
            if !authorized() { session.cancel(); dismiss() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notice in
            if notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                session.interrupt()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notice in
            guard session.phase == .recording,
                  let reason = notice.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            if [AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue].contains(reason) {
                session.interrupt()
            }
        }
        .onDisappear { session.cancel() }
    }

    @ViewBuilder private var controls: some View {
        switch session.phase {
        case .recording:
            TimelineView(.periodic(from: started, by: 1)) { time in
                let seconds = max(0, min(60, Int(time.date.timeIntervalSince(started))))
                Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                    .monospacedDigit().font(.title2).foregroundStyle(.secondary)
            }
            Button { Task { await session.stop() } } label: {
                Label("Stop", systemImage: "stop.fill").frame(minWidth: 96, minHeight: 48)
            }
            .choraiGlassButton(prominent: true).accessibilityIdentifier("voice.stop")
        case .needsDownload:
            Text("Download Apple’s speech model for your language before recording.")
            Button("Download and start") { Task { await session.start(prepareModel: true) } }
                .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("voice.download")
            typeInstead
        case let .failed(reason):
            Text(message(reason)).accessibilityIdentifier("voice.notice")
            if !session.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("Use text") { if let text = session.takeText() { complete(text) } }
                    .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("voice.use")
            }
            if reason != .unsupported && reason != .microphone {
                Button("Try again") { Task { await session.start() } }
                    .frame(minHeight: 44).accessibilityIdentifier("voice.retry")
            }
            if session.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { typeInstead }
        case .downloading: ProgressView("Preparing on-device speech…")
        case .finishing, .ready: ProgressView("Finishing…")
        case .idle, .checking, .starting: ProgressView("Preparing…")
        }
    }

    private var typeInstead: some View {
        Button("Type instead") { session.cancel(); complete("") }
            .frame(minHeight: 44).accessibilityIdentifier("voice.type")
    }

    private func message(_ reason: VoiceNoteSession.Failure) -> String {
        switch reason {
        case .unsupported: return "On-device speech isn’t available for this iPhone or language."
        case .preparation: return "The speech model couldn’t be prepared."
        case .microphone: return "Allow microphone access in Settings to record a voice note."
        case .silence: return "No speech was recognized."
        case .interrupted: return "Recording stopped. The last words may be missing."
        }
    }
}

#if DEBUG
@MainActor
final class FixtureVoiceSource: VoiceNoteSource {
    let scenario: String
    var installed = false
    private var take = 0
    var receive: (@MainActor (String) -> Void)?
    init(_ scenario: String) { self.scenario = scenario }
    func readiness() async -> VoiceNoteReadiness {
        if scenario == "voice-unavailable" { return .unavailable }
        return scenario == "voice-download" && !installed ? .needsDownload : .ready
    }
    func install() async throws { installed = true }
    func microphonePermission() async -> Bool { scenario != "voice-denied" }
    func start(finalText: @escaping @MainActor (String) -> Void,
               interrupted: @escaping @MainActor () -> Void) async throws {
        receive = finalText
    }
    func finish() async throws {
        if scenario == "voice-retry" {
            take += 1
            if take == 1 { receive?("Interrupted fragment"); throw CancellationError() }
            if take == 2 { return }
        }
        if scenario != "voice-silence" { receive?(scenario == "voice-restart" ? "Relaunch idea" : "Friday proposal") }
        if scenario == "voice-interrupted" { throw CancellationError() }
    }
    func cancel() { receive = nil }
}

@available(iOS 26.0, *)
struct VoiceNoteFixture: View {
    let scenario: String
    @StateObject private var owner = BackgroundRecoveryFixtureOwner()
    @State private var draft: String?
    @State private var prepared = false

    var body: some View {
        ZStack {
            if let draft {
                NewNoteView(initialText: draft, creationID: owner.id, suppliedService: owner.editor(new: true),
                            localNotes: owner.notes)
                    .safeAreaInset(edge: .bottom) { VoiceDraftCheck(library: owner.library) }
            } else if prepared {
                VoiceNoteButton(create: { draft = $0 }, makeSource: { FixtureVoiceSource(scenario) },
                                permission: { { true } })
            } else { ProgressView() }
        }
        .task {
            await owner.library.configure(scope: owner.scope, cloudEnabled: false)
            prepared = true
        }
    }
}

private struct VoiceDraftCheck: View {
    @ObservedObject var library: NoteLibraryStore
    var body: some View { Text(proof).accessibilityIdentifier("voice.local-check") }

    private var proof: String {
        if library.notes.isEmpty { return "No saved draft" }
        guard library.notes.count == 1, let first = library.notes.first, !first.isPublic,
              first.body.content.contains("Friday proposal"),
              !first.body.content.contains("Interrupted fragment") else { return "Unexpected draft" }
        return first.body.content.contains("More") ? "Edited private draft" : "One private draft"
    }
}
#endif
