import Testing
@testable import GlassEQApp

@Suite
struct AudioRenderWatchdogTests {
    @Test
    func advancingRenderHeartbeatPreventsRecovery() {
        var playback = WatchdogTimeline()

        #expect(playback.observe(at: 0, frames: 100) == nil)
        #expect(playback.observe(at: 2, frames: 200) == nil)
        #expect(playback.observe(at: 4, frames: 200) == nil)
    }

    @Test
    func firstStallRestartsAndRepeatedStallStops() {
        var playback = WatchdogTimeline()

        _ = playback.observe(at: 0, frames: 100)
        #expect(playback.observe(at: 3, frames: 100) == .restart)
        #expect(playback.observe(at: 5, frames: 100) == nil)

        _ = playback.observe(at: 6, frames: 0, generation: 2)
        #expect(playback.observe(at: 9, frames: 0, generation: 2) == .stop)
    }

    @Test
    func generationChangeAndPauseResetHeartbeatWithoutForgettingRecovery() {
        var playback = WatchdogTimeline()

        _ = playback.observe(at: 0, frames: 10)
        #expect(playback.observe(at: 3, frames: 10) == .restart)
        #expect(playback.observe(at: 4, frames: 10, running: false) == nil)
        #expect(playback.observe(at: 5, frames: 0, generation: 2) == nil)
        #expect(playback.observe(at: 8, frames: 0, generation: 2) == .stop)
    }

    @Test
    func recoveryHistoryDoesNotLeakAcrossRoutes() {
        var playback = WatchdogTimeline()
        let nextRoute = AudioRenderWatchdogRoute(
            outputDeviceUID: "output-b",
            nominalSampleRate: 48_000
        )

        _ = playback.observe(at: 0, frames: 0)
        #expect(playback.observe(at: 3, frames: 0) == .restart)
        _ = playback.observe(at: 4, frames: 0, generation: 2, route: nextRoute)

        #expect(playback.observe(at: 7, frames: 0, generation: 2, route: nextRoute) == .restart)
    }

    @Test
    func recoveryHistoryDoesNotLeakAcrossNativeStreams() {
        var playback = WatchdogTimeline()
        let firstStream = AudioRenderWatchdogRoute(
            outputDeviceUID: "output-a",
            nativeOutputStreamIndex: 0,
            nominalSampleRate: 48_000
        )
        let secondStream = AudioRenderWatchdogRoute(
            outputDeviceUID: "output-a",
            nativeOutputStreamIndex: 1,
            nominalSampleRate: 48_000
        )

        _ = playback.observe(at: 0, frames: 0, route: firstStream)
        #expect(playback.observe(at: 3, frames: 0, route: firstStream) == .restart)
        _ = playback.observe(at: 4, frames: 0, generation: 2, route: secondStream)

        #expect(playback.observe(at: 7, frames: 0, generation: 2, route: secondStream) == .restart)
    }

    @Test
    func explicitResetForgetsAutomaticRecoveryHistory() {
        var playback = WatchdogTimeline()

        _ = playback.observe(at: 0, frames: 0)
        #expect(playback.observe(at: 3, frames: 0) == .restart)

        playback.watchdog.reset()
        _ = playback.observe(at: 4, frames: 0, generation: 2)
        #expect(playback.observe(at: 7, frames: 0, generation: 2) == .restart)
    }

    @Test
    func deadlineBurstRequiresThreeMissesInsideOneSecond() {
        var detector = AudioRenderDeadlineBurstDetector(
            requiredMisses: 3,
            window: .seconds(1)
        )
        let start = ContinuousClock.now

        let first = detector.observe(newMisses: 1, at: start)
        let second = detector.observe(
            newMisses: 1,
            at: start.advanced(by: .milliseconds(500))
        )
        let third = detector.observe(
            newMisses: 1,
            at: start.advanced(by: .milliseconds(900))
        )
        let fourth = detector.observe(
            newMisses: 2,
            at: start.advanced(by: .seconds(2))
        )
        let fifth = detector.observe(
            newMisses: 1,
            at: start.advanced(by: .seconds(4))
        )

        #expect(!first)
        #expect(!second)
        #expect(third)
        #expect(!fourth)
        #expect(!fifth)
    }

    @Test
    func deadlineBurstUsesARollingWindow() {
        var detector = AudioRenderDeadlineBurstDetector(
            requiredMisses: 3,
            window: .seconds(1)
        )
        let start = ContinuousClock.now

        let first = detector.observe(newMisses: 1, at: start)
        let second = detector.observe(
            newMisses: 1,
            at: start.advanced(by: .milliseconds(900))
        )
        let third = detector.observe(
            newMisses: 1,
            at: start.advanced(by: .milliseconds(1_100))
        )
        let fourth = detector.observe(
            newMisses: 1,
            at: start.advanced(by: .milliseconds(1_200))
        )

        #expect(!first)
        #expect(!second)
        #expect(!third)
        #expect(fourth)
    }

    @Test
    func fixedBufferRecoveryRebuildsThenClimbsWithoutChangingPreference() {
        var recovery = FixedBufferRecoverySession(
            runtimeFrameSize: 16,
            repeatedFailureWindow: .seconds(60)
        )
        let start = ContinuousClock.now

        let first = recovery.observeFailure(at: start)
        let second = recovery.observeFailure(
            at: start.advanced(by: .seconds(10))
        )
        #expect(first == .rebuild(frameSize: 16))
        #expect(second == .temporarilyIncrease(frameSize: 32))
        #expect(recovery.runtimeFrameSize == 32)
        let third = recovery.observeFailure(
            at: start.advanced(by: .seconds(20))
        )
        #expect(third == .temporarilyIncrease(frameSize: 64))
        #expect(recovery.runtimeFrameSize == 64)
        let fourth = recovery.observeFailure(
            at: start.advanced(by: .seconds(30))
        )
        #expect(fourth == .temporarilyIncrease(frameSize: 128))
        #expect(recovery.runtimeFrameSize == 128)
        let fifth = recovery.observeFailure(at: start.advanced(by: .seconds(40)))
        #expect(fifth == .stop)
    }

    @Test
    func fixedBufferRecoveryRebuildsCurrentRuntimeRungAfterQuietWindow() {
        var recovery = FixedBufferRecoverySession(
            runtimeFrameSize: 32,
            repeatedFailureWindow: .seconds(60)
        )
        let start = ContinuousClock.now

        let first = recovery.observeFailure(at: start)
        let second = recovery.observeFailure(
            at: start.advanced(by: .seconds(61))
        )
        #expect(first == .rebuild(frameSize: 32))
        #expect(second == .rebuild(frameSize: 32))
    }
}

private struct WatchdogTimeline {
    var watchdog = AudioRenderWatchdog(stallThreshold: .seconds(3), repeatedFailureWindow: .seconds(60))
    let start = ContinuousClock.now

    mutating func observe(
        at seconds: Int, frames: UInt64, generation: Int = 1,
        route: AudioRenderWatchdogRoute = .init(outputDeviceUID: "output-a", nominalSampleRate: 48_000),
        running: Bool = true
    ) -> AudioRenderWatchdogAction? {
        watchdog.observe(
            generation: generation, route: route, isRunning: running,
            playedFrames: frames, at: start.advanced(by: .seconds(seconds))
        )
    }
}
