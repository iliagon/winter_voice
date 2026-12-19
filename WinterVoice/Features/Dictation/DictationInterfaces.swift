import Foundation

@MainActor
protocol DictationInteracting: AnyObject {
    func beginPushToTalk()
    func endPushToTalk()
    func togglePushToTalk()
}

@MainActor
protocol TextProcessing: AnyObject {
    func process(_ text: String) -> String
}

@MainActor
protocol HistoryRecording: AnyObject {
    func record(text: String)
}

@MainActor
final class IdentityTextProcessor: TextProcessing {
    func process(_ text: String) -> String { text }
}

@MainActor
final class NoopHistoryRecorder: HistoryRecording {
    func record(text: String) {}
}

/// Behavior toggles the dictation pipeline reads at session time.
@MainActor
protocol DictationBehaviorProviding: AnyObject {
    /// Deliver transcripts to the clipboard instead of typing them into the
    /// focused field.
    var copiesInsteadOfInserting: Bool { get }
}

@MainActor
final class DefaultDictationBehavior: DictationBehaviorProviding {
    let copiesInsteadOfInserting = false
}

/// Copy-mode delivery: leaves the transcript on the pasteboard for the user
/// to paste themselves.
@MainActor
protocol TranscriptCopying: AnyObject {
    func copy(_ text: String) -> Bool
}

/// Something the transcriber noticed while recording that the dictation
/// flow should react to.
enum TranscriberEvent: Equatable, Sendable {
    /// Live streaming dropped; recording continues and the audio is uploaded
    /// when the user stops.
    case connectionLost
    /// The service asked to end the recording now.
    case stopRequested
}

@MainActor
protocol SpeechTranscribing: AnyObject {
    func validateConfiguration() throws
    func start() async throws
    func stop() async throws -> String
    func cancel()
    func setEventHandler(_ handler: @escaping @MainActor (TranscriberEvent) -> Void)
}

extension SpeechTranscribing {
    func setEventHandler(_ handler: @escaping @MainActor (TranscriberEvent) -> Void) {}
}

struct RecordedAudio: Sendable {
    let samples: [Float]
    let sampleRate: Double
}

@MainActor
protocol AudioRecording: AnyObject {
    func start() throws
    func stop() throws -> RecordedAudio
    func cancel()
    /// Whether the recorder can also stream 48 kHz PCM16 while recording.
    var supportsLiveAudio: Bool { get }
    /// Receives live PCM16 frames for sessions started after it is set;
    /// `stop()` flushes the last partial frame before returning.
    func setLiveAudioSink(_ sink: LiveAudioSink?)
}

extension AudioRecording {
    var supportsLiveAudio: Bool { false }
    func setLiveAudioSink(_ sink: LiveAudioSink?) {}
}

@MainActor
protocol TextInjecting: AnyObject {
    func captureTarget() throws -> TextInsertionTarget
    /// Where the captured field's caret is on screen, for placing the panel.
    func anchor(for target: TextInsertionTarget) -> CaretAnchor?
    @discardableResult
    func insert(_ text: String, into target: TextInsertionTarget) async throws -> InsertionOutcome
    func discard(_ target: TextInsertionTarget)
}

extension TextInjecting {
    func anchor(for target: TextInsertionTarget) -> CaretAnchor? { nil }
}

@MainActor
protocol PermissionManaging: AnyObject {
    func snapshot() -> PermissionSnapshot
    func request(_ permission: AppPermission) async -> PermissionStatus
}

@MainActor
protocol HotkeyCaptureSuspending: AnyObject {
    func suspendMatching()
    func resumeMatching()
}
