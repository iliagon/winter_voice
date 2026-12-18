import Foundation

@MainActor
final class ConfiguredTranscriber: SpeechTranscribing {
    private let recorder: AudioRecording
    private let configuration: ProviderConfigurationStore
    private let remoteProvider: RemoteTranscriptionProvider

    init(
        recorder: AudioRecording,
        configuration: ProviderConfigurationStore,
        remoteProvider: RemoteTranscriptionProvider = .init()
    ) {
        self.recorder = recorder
        self.configuration = configuration
        self.remoteProvider = remoteProvider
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
        try recorder.start()
        if configuration.remote.kind == .chatGPTWeb {
            // Refresh an expiring token while the user speaks; stop() joins
            // the same refresh, and reports its failure if it had one.
            Task { [configuration] in _ = try? await configuration.chatGPTAccessToken() }
        }
    }

    func stop() async throws -> String {
        let audio = try recorder.stop()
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
        recorder.cancel()
    }
}
