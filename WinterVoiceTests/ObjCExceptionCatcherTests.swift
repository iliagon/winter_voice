import AVFoundation
import XCTest
@testable import WinterVoice

@MainActor
final class ObjCExceptionCatcherTests: XCTestCase {
    func testRunReturnsNormallyWhenNothingRaises() throws {
        var ran = false
        try ObjCExceptionCatcher.run { ran = true }
        XCTAssertTrue(ran)
    }

    func testRaisedExceptionBecomesThrownError() {
        XCTAssertThrowsError(try ObjCExceptionCatcher.run {
            NSException(name: .internalInconsistencyException, reason: "boom", userInfo: nil).raise()
        }) { error in
            XCTAssertEqual((error as NSError).domain, WVObjCExceptionErrorDomain)
            XCTAssertEqual(error.localizedDescription, "boom")
        }
    }

    /// AVAudioEngine raises (rather than throws) on a second tap on one bus,
    /// the same way it raises on a tap format that no longer matches the
    /// device. Raised inside an async main-actor job, such an exception used
    /// to leave the concurrency runtime pointing at a dead stack frame, and
    /// the next main-actor isolation check crashed.
    func testAudioEngineRaiseInsideAsyncJobLeavesMainActorUsable() async throws {
        let engine = AVAudioEngine()
        let mixer = engine.mainMixerNode
        let format = mixer.outputFormat(forBus: 0)
        mixer.installTap(onBus: 0, bufferSize: 1_024, format: format) { @Sendable _, _ in }
        defer { mixer.removeTap(onBus: 0) }

        XCTAssertThrowsError(try ObjCExceptionCatcher.run {
            mixer.installTap(onBus: 0, bufferSize: 1_024, format: format) { @Sendable _, _ in }
        })

        await Task.yield()
        let isolated: @MainActor () -> Bool = { true }
        let result = await Task { @MainActor in isolated() }.value
        XCTAssertTrue(result)
    }
}
