import Foundation
import os

@MainActor
final class ConfiguredTranscriber: SpeechTranscribing {
    /// `defaults write <bundle id> WVDisableStreamingDictation -bool YES`
    /// sends ChatGPT dictation through the one-shot upload only.
    static let disableStreamingKey = "WVDisableStreamingDictation"
    private static let log = Logger(subsystem: "WinterVoice", category: "Transcription")

    private let recorder: AudioRecording
    private let configuration: ProviderConfigurationStore
    private let remoteProvider: RemoteTranscriptionProvider
    private let makeSocket: @Sendable (URLRequest) -> any DictationWebSocket
    private let defaults: UserDefaults
    private var streaming: LiveDictationSession?
    /// The session `stop()` is finishing; `cancel()` must still reach it, so
    /// an abort during processing does not wait on a slow connect.
    private var finishing: LiveDictationSession?
    private var eventHandler: (@MainActor (TranscriberEvent) -> Void)?

    init(
        recorder: AudioRecording,
        configuration: ProviderConfigurationStore,
        remoteProvider: RemoteTranscriptionProvider = .init(),
        makeSocket: @escaping @Sendable (URLRequest) -> any DictationWebSocket = URLSessionDictationWebSocket.make,
        defaults: UserDefaults = .standard
    ) {
        self.recorder = recorder
        self.configuration = configuration
        self.remoteProvider = remoteProvider
        self.makeSocket = makeSocket
        self.defaults = defaults
    }

    func setEventHandler(_ handler: @escaping @MainActor (TranscriberEvent) -> Void) {
        eventHandler = handler
    }

    func validateConfiguration() throws {
        let readiness = configuration.readiness()
        guard readiness.isReady else {
            throw DictationFailure(
                message: "Remote transcription provider is not configured.",
                recovery: readiness.detail
            )
        }
    }

    func start() async throws {
        try validateConfiguration()
        cancelStreaming()
        let streams = configuration.remote.kind == .chatGPTWeb
            && recorder.supportsLiveAudio
            && !defaults.bool(forKey: Self.disableStreamingKey)
        let session = streams ? LiveDictationSession() : nil
        recorder.setLiveAudioSink(session.map { session -> LiveAudioSink in
            { @Sendable pcm16 in session.receive(pcm16) }
        })
        do { try recorder.start() } catch {
            recorder.setLiveAudioSink(nil)
            throw error
        }
        if let session {
            streaming = session
            session.connectTask = Task { [weak self] in await self?.connect(session) }
        } else if configuration.remote.kind == .chatGPTWeb {
            // Refresh an expiring token while the user speaks; stop() joins
            // the same refresh, and reports its failure if it had one.
            Task { [configuration] in _ = try? await configuration.chatGPTAccessToken() }
        }
    }

    /// Opens the stream while the user is already speaking: audio captured
    /// meanwhile waits in the session and is sent once the stream exists.
    private func connect(_ session: LiveDictationSession) async {
        defer { session.markConnectAttempted() }
        let token: String
        do { token = try await configuration.chatGPTAccessToken() } catch {
            // stop() uploads instead and reports the token problem there.
            streamLost(session, reason: Self.describe(error))
            return
        }
        // stop() may already have taken the session; it still waits for
        // this stream. Only a cancelled session is abandoned.
        guard !session.isCancelled else { return }
        let attemptID = UUID()
        let socket = makeSocket(ChatGPTDictationProtocol.request(accessToken: token, attemptID: attemptID))
        let stream = ChatGPTDictationStream(
            socket: socket,
            startMessage: ChatGPTDictationProtocol.sessionStart(
                sessionID: UUID(),
                attemptID: attemptID,
                language: configuration.languageCode
            ),
            onFailure: { [weak self] failure in
                Task { @MainActor in self?.streamLost(session, reason: failure.message) }
            },
            onStopRequested: { [weak self] in
                Task { @MainActor in
                    guard let self, self.streaming === session else { return }
                    self.eventHandler?(.stopRequested)
                }
            }
        )
        stream.start()
        session.attach(stream)
    }

    private func streamLost(_ session: LiveDictationSession, reason: String) {
        guard streaming === session, !session.isFinishing else { return }
        Self.log.notice("Streaming dictation lost: \(reason, privacy: .public)")
        eventHandler?(.connectionLost)
    }

    func stop() async throws -> String {
        let session = streaming
        streaming = nil
        session?.isFinishing = true
        recorder.setLiveAudioSink(nil)
        let audio: RecordedAudio
        do { audio = try recorder.stop() } catch {
            session?.cancel()
            throw error
        }
        if let session {
            finishing = session
            defer { if finishing === session { finishing = nil } }
            await session.waitUntilConnectAttempted()
            if session.isCancelled { throw CancellationError() }
            if let stream = session.stream {
                do {
                    return try await stream.finish()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Same recovery as the web composer: upload the whole
                    // recording through the one-shot endpoint.
                    Self.log.notice("Streaming dictation failed, uploading instead: \(Self.describe(error), privacy: .public)")
                }
            }
        }
        return try await upload(audio)
    }

    private static func describe(_ error: Error) -> String {
        (error as? DictationFailure).map { "\($0.message) \($0.recovery)" } ?? error.localizedDescription
    }

    private func upload(_ audio: RecordedAudio) async throws -> String {
        let remote = configuration.remote
        guard remote.kind == .chatGPTWeb else {
            return try await transcribe(audio, remote: remote, apiKey: try configuration.apiKey())
        }
        let token = try await configuration.chatGPTAccessToken()
        do {
            return try await transcribe(audio, remote: remote, apiKey: token)
        } catch let failure as DictationFailure
            where failure == ChatGPTAccessToken.rejectedFailure
            && (configuration.hasChatGPTSession || configuration.hasChatGPTLogin) {
            // Same as chatgpt.com on a token_expired answer: mint a new
            // token from the session and retry once.
            let fresh = try await configuration.chatGPTAccessToken(rejected: token)
            return try await transcribe(audio, remote: remote, apiKey: fresh)
        }
    }

    private func transcribe(_ audio: RecordedAudio, remote: RemoteProviderConfiguration, apiKey: String?) async throws -> String {
        try await remoteProvider.transcribe(
            audio: audio,
            configuration: remote,
            language: configuration.languageCode,
            apiKey: apiKey
        )
    }

    func cancel() {
        cancelStreaming()
        recorder.setLiveAudioSink(nil)
        recorder.cancel()
    }

    private func cancelStreaming() {
        streaming?.cancel()
        streaming = nil
        finishing?.cancel()
        finishing = nil
    }
}

/// Bridges the recorder's audio thread to a stream that is still being
/// opened: frames captured before the stream exists are held, then flushed
/// in order.
final class LiveDictationSession: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [Data] = []
    private var attached: ChatGPTDictationStream?
    private var cancelled = false
    /// Main-actor bookkeeping only.
    var connectTask: Task<Void, Never>?
    var isFinishing = false
    private var connectAttempted = false
    private var connectWaiters: [CheckedContinuation<Void, Never>] = []

    var stream: ChatGPTDictationStream? { lock.withLock { attached } }
    var isCancelled: Bool { lock.withLock { cancelled } }

    func receive(_ pcm16: Data) {
        let stream: ChatGPTDictationStream? = lock.withLock {
            guard !cancelled else { return nil }
            if attached == nil { held.append(pcm16) }
            return attached
        }
        stream?.append(pcm16)
    }

    func attach(_ stream: ChatGPTDictationStream) {
        // Flush under the lock so no newer frame can overtake held ones.
        let wasCancelled: Bool = lock.withLock {
            guard !cancelled else { return true }
            held.forEach(stream.append)
            held = []
            attached = stream
            return false
        }
        if wasCancelled { stream.cancel() }
    }

    /// Returns once the stream was attached or given up on, or the session
    /// is cancelled, whichever comes first.
    func waitUntilConnectAttempted() async {
        await withCheckedContinuation { continuation in
            let done = lock.withLock { () -> Bool in
                if connectAttempted || cancelled { return true }
                connectWaiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    func markConnectAttempted() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            connectAttempted = true
            defer { connectWaiters = [] }
            return connectWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func cancel() {
        let (stream, waiters) = lock.withLock { () -> (ChatGPTDictationStream?, [CheckedContinuation<Void, Never>]) in
            cancelled = true
            held = []
            defer { connectWaiters = [] }
            return (attached, connectWaiters)
        }
        connectTask?.cancel()
        stream?.cancel()
        waiters.forEach { $0.resume() }
    }
}
