import CoreAudio
import Foundation
import GlassEQCore
import Synchronization

public enum AudioEngineState: Equatable, Sendable {
    case stopped
    case running(output: AudioOutputDevice)
    case failed(String)
}

public typealias AudioRenderTimingMetrics = GlassEQCore.AudioRenderTimingMetrics
public typealias AudioCallbackSizeObservation = GlassEQCore.AudioCallbackSizeObservation
public typealias AggregateAudioRouteFingerprint = GlassEQCore.AggregateAudioRouteFingerprint
public typealias AudioEngineMetrics = GlassEQCore.AudioEngineMetrics

/// Identifies the latest published and completed DSP banks. The target returned by publication is
/// stored in that exact prepared bank, so an older in-flight transition cannot satisfy its wait.
/// Values reset with the runtime, which makes a stale target time out rather than match.
public struct DSPTransitionProgress: Equatable, Sendable {
    public struct Target: Equatable, Sendable {
        let id: UInt64
    }

    public var published: UInt64
    public var completed: UInt64

    public init(published: UInt64 = 0, completed: UInt64 = 0) {
        self.published = published
        self.completed = completed
    }

    public var latestPublishedTarget: Target? {
        published == 0 ? nil : Target(id: published)
    }

    public func hasCompleted(_ target: Target) -> Bool {
        completed == target.id
    }
}

public struct AudioDeviceLatencyMetadata: Equatable, Sendable {
    public var objectID: AudioObjectID
    public var bufferFrameSize: UInt32?
    public var inputStreamChannelCounts: [Int]?
    public var outputStreamChannelCounts: [Int]?
    public var inputLatencyFrames: UInt32?
    public var inputSafetyOffsetFrames: UInt32?
    public var inputSafetyOffsetSettable: Bool?
    public var outputLatencyFrames: UInt32?
    public var outputSafetyOffsetFrames: UInt32?
    public var outputSafetyOffsetSettable: Bool?

    public init(
        objectID: AudioObjectID,
        bufferFrameSize: UInt32?,
        inputStreamChannelCounts: [Int]?,
        outputStreamChannelCounts: [Int]?,
        inputLatencyFrames: UInt32?,
        inputSafetyOffsetFrames: UInt32?,
        inputSafetyOffsetSettable: Bool?,
        outputLatencyFrames: UInt32?,
        outputSafetyOffsetFrames: UInt32?,
        outputSafetyOffsetSettable: Bool?
    ) {
        self.objectID = objectID
        self.bufferFrameSize = bufferFrameSize
        self.inputStreamChannelCounts = inputStreamChannelCounts
        self.outputStreamChannelCounts = outputStreamChannelCounts
        self.inputLatencyFrames = inputLatencyFrames
        self.inputSafetyOffsetFrames = inputSafetyOffsetFrames
        self.inputSafetyOffsetSettable = inputSafetyOffsetSettable
        self.outputLatencyFrames = outputLatencyFrames
        self.outputSafetyOffsetFrames = outputSafetyOffsetFrames
        self.outputSafetyOffsetSettable = outputSafetyOffsetSettable
    }
}

public struct AudioEngineLatencyMetadata: Equatable, Sendable {
    public var physicalDevice: AudioDeviceLatencyMetadata
    public var aggregateDevice: AudioDeviceLatencyMetadata

    public init(
        physicalDevice: AudioDeviceLatencyMetadata,
        aggregateDevice: AudioDeviceLatencyMetadata
    ) {
        self.physicalDevice = physicalDevice
        self.aggregateDevice = aggregateDevice
    }
}

private struct AudioEngineInternalError: Error, LocalizedError {
    var message: String

    var errorDescription: String? {
        message
    }
}

struct AudioEngineProfileUpdateUnavailable: Error, LocalizedError {
    var errorDescription: String? {
        "The audio output is being rebuilt; the profile change was not applied."
    }
}

private func sanitizedRampFrameCount(
    sampleRate: Double, durationSeconds: Double, defaultDuration: Double, minimum: Int
) -> Int {
    let validRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
    let validDuration = durationSeconds.isFinite && durationSeconds > 0 ? durationSeconds : defaultDuration
    return max(Int((validRate * validDuration).rounded()), minimum)
}

private func smoothstep(_ progress: Float) -> Float {
    progress * progress * (3 - 2 * progress)
}

struct RealtimeOutputFade: Sendable {
    // Five milliseconds removes callback-boundary steps without delaying steady-state audio.
    static let durationSeconds = 0.005

    private let rampFrameCount: Int
    private(set) var gain: Float
    private var startGain: Float
    private var targetGain: Float
    private var completedFrames = 0
    private var remainingFrames = 0

    init(
        sampleRate: Double,
        initiallyMuted: Bool = true,
        durationSeconds: Double = Self.durationSeconds
    ) {
        self.rampFrameCount = sanitizedRampFrameCount(
            sampleRate: sampleRate, durationSeconds: durationSeconds, defaultDuration: Self.durationSeconds, minimum: 1)
        let initialGain: Float = initiallyMuted ? 0 : 1
        self.gain = initialGain
        self.startGain = initialGain
        self.targetGain = initialGain
    }

    var isMuted: Bool {
        remainingFrames == 0 && gain == 0
    }

    mutating func setMuted(_ isMuted: Bool) {
        let nextTarget: Float = isMuted ? 0 : 1
        guard nextTarget != targetGain else {
            return
        }
        startGain = gain
        targetGain = nextTarget
        completedFrames = 0
        remainingFrames = rampFrameCount
    }

    mutating func apply(
        to samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) {
        let channels = max(channelCount, 1)
        let availableFrames = min(max(frameCount, 0), samples.count / channels)
        guard availableFrames > 0 else {
            return
        }

        if remainingFrames == 0 {
            guard gain != 1 else {
                return
            }
            for index in 0..<(availableFrames * channels) {
                samples[index] = 0
            }
            return
        }

        var sampleIndex = 0
        for _ in 0..<availableFrames {
            let frameGain = gain
            for channel in 0..<channels {
                samples[sampleIndex + channel] *= frameGain
            }
            sampleIndex += channels
            advance()
        }
    }

    private mutating func advance() {
        guard remainingFrames > 0 else {
            return
        }
        remainingFrames -= 1
        if remainingFrames == 0 {
            gain = targetGain
        } else {
            completedFrames += 1
            let smoothedProgress = smoothstep(Float(completedFrames) / Float(rampFrameCount))
            gain = startGain + (targetGain - startGain) * smoothedProgress
        }
    }
}

struct RealtimeOutputDeclicker: Sendable {
    static let durationSeconds = 64.0 / 48_000.0

    private let correctionFrameCount: Int
    private var lastSamples: [Float]
    private var correctionAnchors: [Float]
    private var hasLastSamples = false
    private var correctionPending = false
    private var completedCorrectionFrames = 0
    private var remainingCorrectionFrames = 0

    init(
        sampleRate: Double,
        channelCount: Int,
        durationSeconds: Double = Self.durationSeconds
    ) {
        self.correctionFrameCount = sanitizedRampFrameCount(
            sampleRate: sampleRate, durationSeconds: durationSeconds, defaultDuration: Self.durationSeconds, minimum: 2)
        let channels = max(channelCount, 1)
        self.lastSamples = Array(repeating: 0, count: channels)
        self.correctionAnchors = Array(repeating: 0, count: channels)
    }

    mutating func markDiscontinuity() {
        correctionPending = true
    }

    mutating func apply(
        to samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) {
        guard channelCount == lastSamples.count else {
            return
        }
        let availableFrames = min(max(frameCount, 0), samples.count / channelCount)
        guard availableFrames > 0 else {
            return
        }

        if correctionPending {
            correctionPending = false
            if hasLastSamples {
                for channel in 0..<channelCount {
                    correctionAnchors[channel] = lastSamples[channel]
                }
                completedCorrectionFrames = 0
                remainingCorrectionFrames = correctionFrameCount
            }
        }

        let framesToCorrect = min(availableFrames, remainingCorrectionFrames)
        if framesToCorrect > 0 {
            var sampleIndex = 0
            for _ in 0..<framesToCorrect {
                let smoothedProgress = smoothstep(
                    Float(completedCorrectionFrames) / Float(correctionFrameCount - 1))
                for channel in 0..<channelCount {
                    let anchor = correctionAnchors[channel]
                    samples[sampleIndex + channel] =
                        anchor
                        + (samples[sampleIndex + channel] - anchor) * smoothedProgress
                }
                completedCorrectionFrames += 1
                remainingCorrectionFrames -= 1
                sampleIndex += channelCount
            }
        }

        let lastFrameIndex = (availableFrames - 1) * channelCount
        for channel in 0..<channelCount {
            lastSamples[channel] = samples[lastFrameIndex + channel]
        }
        hasLastSamples = true
    }
}

final class RealtimeExtremeDurationTracker: @unchecked Sendable {
    private typealias Buckets = InlineArray<513, UInt64>

    private static let fineBucketCount = 256
    private static let fineBucketWidthNanoseconds: UInt64 = 250
    private static let coarseBucketCount = 256
    private static let coarseBucketWidthNanoseconds: UInt64 = 4_000
    private static let overflowBucket = fineBucketCount + coarseBucketCount
    private static let bucketCount = overflowBucket + 1
    private static let publishInterval: UInt64 = 1_024

    private let requestedGeneration = Atomic<UInt64>(0)
    private let publishedObservations = Atomic<UInt64>(0)
    private let publishedP50Nanoseconds = Atomic<UInt64>(0)
    private let publishedP99Nanoseconds = Atomic<UInt64>(0)
    private let publishedP999Nanoseconds = Atomic<UInt64>(0)
    private let publishedP9999Nanoseconds = Atomic<UInt64>(0)
    private let publishedMaximumNanoseconds = Atomic<UInt64>(0)
    private var localGeneration: UInt64 = 0
    private var bucketGenerations: Buckets = .init(repeating: .max)
    private var bucketCounts: Buckets = .init(repeating: 0)
    private var observations: UInt64 = 0
    private var maximumNanoseconds: UInt64 = 0
    private let publishPhase: UInt64

    init(publishPhase: UInt64 = 0) {
        self.publishPhase = publishPhase % Self.publishInterval
        precondition(bucketGenerations.count == Self.bucketCount)
        precondition(bucketCounts.count == Self.bucketCount)
    }

    func record(_ nanoseconds: UInt64) {
        adoptRequestedGeneration()
        let bucket = Self.bucketIndex(for: nanoseconds)
        if bucketGenerations[bucket] != localGeneration {
            bucketGenerations[bucket] = localGeneration
            bucketCounts[bucket] = 0
        }
        bucketCounts[bucket] &+= 1
        observations &+= 1
        if nanoseconds > maximumNanoseconds {
            maximumNanoseconds = nanoseconds
            publishedMaximumNanoseconds.store(nanoseconds, ordering: .relaxed)
        }
        if observations == 1
            || (observations &+ publishPhase).isMultiple(of: Self.publishInterval)
        {
            publish()
        }
    }

    func reset() {
        requestedGeneration.wrappingAdd(1, ordering: .releasing)
        publishedObservations.store(0, ordering: .relaxed)
        publishedP50Nanoseconds.store(0, ordering: .relaxed)
        publishedP99Nanoseconds.store(0, ordering: .relaxed)
        publishedP999Nanoseconds.store(0, ordering: .relaxed)
        publishedP9999Nanoseconds.store(0, ordering: .relaxed)
        publishedMaximumNanoseconds.store(0, ordering: .relaxed)
    }

    func snapshot() -> AudioDurationPercentiles {
        let observations = publishedObservations.load(ordering: .acquiring)
        return AudioDurationPercentiles(
            observations: observations,
            p50Nanoseconds: publishedP50Nanoseconds.load(ordering: .relaxed),
            p99Nanoseconds: publishedP99Nanoseconds.load(ordering: .relaxed),
            p999Nanoseconds: publishedP999Nanoseconds.load(ordering: .relaxed),
            p9999Nanoseconds: publishedP9999Nanoseconds.load(ordering: .relaxed),
            maximumNanoseconds: publishedMaximumNanoseconds.load(ordering: .relaxed)
        )
    }

    private func adoptRequestedGeneration() {
        let requested = requestedGeneration.load(ordering: .acquiring)
        guard requested != localGeneration else {
            return
        }
        localGeneration = requested
        observations = 0
        maximumNanoseconds = 0
    }

    private func publish() {
        let p50Rank = Self.rank(for: 0.5, observations: observations)
        let p99Rank = Self.rank(for: 0.99, observations: observations)
        let p999Rank = Self.rank(for: 0.999, observations: observations)
        let p9999Rank = Self.rank(for: 0.9999, observations: observations)
        var cumulative: UInt64 = 0
        var p50: UInt64?
        var p99: UInt64?
        var p999: UInt64?
        var p9999: UInt64?
        for bucket in 0..<Self.bucketCount
        where bucketGenerations[bucket] == localGeneration {
            cumulative &+= bucketCounts[bucket]
            let upperBound = min(
                Self.bucketUpperBound(
                    bucket,
                    maximumNanoseconds: maximumNanoseconds
                ),
                maximumNanoseconds
            )
            if p50 == nil, cumulative >= p50Rank {
                p50 = upperBound
            }
            if p99 == nil, cumulative >= p99Rank {
                p99 = upperBound
            }
            if p999 == nil, cumulative >= p999Rank {
                p999 = upperBound
            }
            if cumulative >= p9999Rank {
                p9999 = upperBound
                break
            }
        }
        publishedMaximumNanoseconds.store(maximumNanoseconds, ordering: .relaxed)
        publishedP50Nanoseconds.store(p50 ?? maximumNanoseconds, ordering: .relaxed)
        publishedP99Nanoseconds.store(p99 ?? maximumNanoseconds, ordering: .relaxed)
        publishedP999Nanoseconds.store(p999 ?? maximumNanoseconds, ordering: .relaxed)
        publishedP9999Nanoseconds.store(p9999 ?? maximumNanoseconds, ordering: .relaxed)
        publishedObservations.store(observations, ordering: .releasing)
    }

    private static func rank(for percentile: Double, observations: UInt64) -> UInt64 {
        max(UInt64(ceil(Double(observations) * percentile)), 1)
    }

    private static func bucketIndex(for nanoseconds: UInt64) -> Int {
        let fineLimit = UInt64(fineBucketCount) * fineBucketWidthNanoseconds
        if nanoseconds < fineLimit {
            return Int(nanoseconds / fineBucketWidthNanoseconds)
        }
        let coarseOffset = nanoseconds - fineLimit
        let coarseBucket = Int(coarseOffset / coarseBucketWidthNanoseconds)
        return coarseBucket < coarseBucketCount
            ? fineBucketCount + coarseBucket
            : overflowBucket
    }

    private static func bucketUpperBound(
        _ bucket: Int,
        maximumNanoseconds: UInt64
    ) -> UInt64 {
        if bucket < fineBucketCount {
            return UInt64(bucket + 1) * fineBucketWidthNanoseconds
        }
        if bucket < overflowBucket {
            let fineLimit = UInt64(fineBucketCount) * fineBucketWidthNanoseconds
            return fineLimit
                + UInt64(bucket - fineBucketCount + 1) * coarseBucketWidthNanoseconds
        }
        return maximumNanoseconds
    }
}

final class RealtimeCallbackSizeTracker: Sendable {
    private let counts = InlineArray<13, Atomic<UInt64>> { _ in Atomic(0) }

    // The first ten counters represent powers of two from 16 through 8192.
    private func bucket(for frames: Int) -> Int {
        if (16...8192).contains(frames), frames.nonzeroBitCount == 1 {
            return frames.trailingZeroBitCount - 4
        }
        switch frames {
        case 480: return 10
        case 960: return 11
        default: return 12
        }
    }

    func record(_ frameCount: Int) {
        counts[bucket(for: frameCount)].wrappingAdd(1, ordering: .relaxed)
    }

    func reset() {
        for index in 0..<counts.count {
            counts[index].store(0, ordering: .relaxed)
        }
    }

    func snapshot() -> [AudioCallbackSizeObservation] {
        let sizes: [Int?] = [16, 32, 64, 128, 256, 480, 512, 960, 1024, 2048, 4096, 8192, nil]
        return sizes.compactMap { frames in
            let observed = counts[bucket(for: frames ?? 0)].load(ordering: .relaxed)
            return observed == 0 ? nil : AudioCallbackSizeObservation(frameCount: frames, observations: observed)
        }
    }
}

public final class SystemTapAudioEngine: @unchecked Sendable {
    private static let preferredAggregateBufferFrameSize: UInt32 = 16
    private static let maximumSupportedCallbackFrames = 8192
    private static let startupQualificationCallbacks: UInt64 = 32
    private static let startupProbationCallbacks: UInt64 = 8
    private static let systemSoundServerBundleID = "systemsoundserverd"
    private static let headsetClockProbeDuration: TimeInterval = 0.5
    private static let headsetAggregateValidationDuration: TimeInterval = 0.75

    struct AggregateStartupQualificationError: Error,
        LocalizedError,
        CustomStringConvertible
    {
        var expectedFrameCount: Int

        var errorDescription: String? {
            "Core Audio did not deliver stable \(expectedFrameCount)-frame callbacks while starting the output."
        }

        var description: String {
            errorDescription ?? "Core Audio callbacks did not settle during startup."
        }
    }

    struct ProcessTapFormatNotSettledError: Error, LocalizedError {
        var expectedSampleRate: Double
        var mainSampleRate: Double
        var systemSoundSampleRate: Double

        var errorDescription: String? {
            "Core Audio process taps are still using \(mainSampleRate) Hz and \(systemSoundSampleRate) Hz while the output is \(expectedSampleRate) Hz."
        }
    }

    private struct ProcessTapFormat {
        var sampleRate: Double
        var channelCount: Int
    }

    final class AggregateCallbackFrameExpectation: Sendable {
        struct Validation {
            fileprivate var expectation: UInt64
            var isValid: Bool
        }

        private static let streakMask = UInt64(UInt16.max)
        // One atomic transition changes the generation, applied size, and startup streak.
        private let state: Atomic<UInt64>

        init(frameCount: Int) {
            self.state = Atomic(
                Self.encodedState(
                    generation: 0,
                    frameCount: frameCount,
                    validCallbackStreak: 0
                ))
        }

        func update(appliedFrameCount: UInt32) {
            let previous = state.load(ordering: .relaxed)
            let generation = UInt32(truncatingIfNeeded: previous >> 32) &+ 1
            state.store(
                Self.encodedState(
                    generation: generation,
                    frameCount: Int(appliedFrameCount),
                    validCallbackStreak: 0
                ),
                ordering: .releasing
            )
        }

        func beginProbation() {
            while true {
                let current = state.load(ordering: .acquiring)
                let generation = UInt32(truncatingIfNeeded: current >> 32) &+ 1
                let frameCount = Int((current >> 16) & UInt64(UInt16.max))
                let exchange = state.compareExchange(
                    expected: current,
                    desired: Self.encodedState(
                        generation: generation,
                        frameCount: frameCount,
                        validCallbackStreak: 0
                    ),
                    ordering: .acquiringAndReleasing
                )
                if exchange.exchanged {
                    return
                }
            }
        }

        func validateCallback(
            mainInputFrameCount: Int,
            systemSoundInputFrameCount: Int,
            outputFrameCount: Int,
            timestampsAreStable: Bool
        ) -> Validation {
            let snapshot = state.load(ordering: .acquiring)
            let expectedFrameCount = Int((snapshot >> 16) & UInt64(UInt16.max))
            return Validation(
                expectation: snapshot & ~Self.streakMask,
                isValid: SystemTapAudioEngine.startupCallbackIsValid(
                    mainInputFrameCount: mainInputFrameCount,
                    systemSoundInputFrameCount: systemSoundInputFrameCount,
                    outputFrameCount: outputFrameCount,
                    expectedFrameCount: expectedFrameCount,
                    timestampsAreStable: timestampsAreStable
                )
            )
        }

        func recordCallback(
            _ validation: Validation,
            metDeadlines: Bool
        ) {
            let current = state.load(ordering: .acquiring)
            guard current & ~Self.streakMask == validation.expectation else {
                return
            }

            let isValid = validation.isValid && metDeadlines
            let currentStreak = current & Self.streakMask
            let nextStreak =
                isValid
                ? min(currentStreak + 1, Self.streakMask)
                : 0
            _ = state.compareExchange(
                expected: current,
                desired: validation.expectation | nextStreak,
                ordering: .acquiringAndReleasing
            )
        }

        var validCallbackStreak: UInt64 {
            state.load(ordering: .acquiring) & Self.streakMask
        }

        private static func encodedState(
            generation: UInt32,
            frameCount: Int,
            validCallbackStreak: UInt16
        ) -> UInt64 {
            let boundedFrameCount = UInt16(
                min(max(frameCount, 1), Int(UInt16.max))
            )
            return UInt64(generation) << 32
                | UInt64(boundedFrameCount) << 16
                | UInt64(validCallbackStreak)
        }
    }

    private struct ControlState {
        var processingMute: CoreAudioResourceCleanupLedger.PendingResources?
        var state: AudioEngineState = .stopped
        var status: AudioEngineStatus = .stopped
        var active: PreparedCombinedAggregate?
        var preferredAggregateBufferFrameSize = SystemTapAudioEngine.preferredAggregateBufferFrameSize
    }

    private struct CombinedRoutePreparation {
        var output: AudioOutputDevice
        var outputStreamIndex: Int
        var outputStreamChannelCounts: [Int]
        var channelPair: (left: Int, right: Int)
    }

    private struct CombinedTapSet {
        var main: AudioObjectID
        var systemSounds: AudioObjectID
        var outputUID: String
        var outputStreamIndex: Int
        var outputNominalSampleRate: Int64

        func readUIDs() throws -> (main: String, systemSounds: String) {
            func uid(of tap: AudioObjectID) throws -> String {
                try CoreAudioDeviceQuery.getStringProperty(objectID: tap, selector: kAudioTapPropertyUID)
            }
            let uids = try (uid(of: main), uid(of: systemSounds))
            guard uids.0 != uids.1 else {
                throw AudioEngineInternalError(message: "Core Audio returned an invalid process-tap composition.")
            }
            return uids
        }
    }

    private struct DetachedCombinedAggregate {
        var deviceID: AudioObjectID
        var ioProcID: AudioDeviceIOProcID?
        var runtime: AudioRuntime?
    }

    private struct PreparedCombinedAggregate {
        var taps: CombinedTapSet
        var deviceID: AudioObjectID
        var ioProcID: AudioDeviceIOProcID
        var runtime: AudioRuntime
        var output: AudioOutputDevice
        var profile: EQProfile

        var resources: DetachedCombinedAggregate {
            DetachedCombinedAggregate(deviceID: deviceID, ioProcID: ioProcID, runtime: runtime)
        }
    }

    enum DSPPublication {
        case activate, compare, restore
    }

    private struct AppliedAudition {
        let audioID: UInt64
        let activationID: UInt64
    }

    private enum AuditionAction {
        case none, begin(UInt64), apply(AppliedAudition)
    }

    // Heap-allocated manually via UnsafeMutablePointer<PreparedDSPConfigSlot> off the render thread
    // and deinitialized/deallocated exclusively in releaseDSPConfigBox on non-realtime threads.
    // Avoiding ARC class ownership ensures the audio thread can never retain, release, or destroy a slot.
    private struct PreparedDSPConfigSlot: ~Copyable {
        let transitionID: UInt64
        var processor: EQProcessor?
        let audition: AuditionAction
        let systemSoundPreampGains: (left: Float, right: Float)
        var retiredProcessor: EQProcessor?
        var nextRetiredPointer: UInt = 0

        init(processor: consuming EQProcessor, transitionID: UInt64, audition: AuditionAction) {
            self.audition = audition
            self.transitionID = transitionID
            self.systemSoundPreampGains = SystemTapAudioEngine.systemSoundPreampGains(for: processor.configuration)
            self.processor = consume processor
        }
    }

    private struct DurationTotals: ~Copyable, Sendable {
        private let minimum = Atomic<UInt64>(.max)
        private let maximum = Atomic<UInt64>(0)
        private let total = Atomic<UInt64>(0)

        func record(_ nanoseconds: UInt64) {
            if nanoseconds < minimum.load(ordering: .relaxed) { minimum.min(nanoseconds, ordering: .relaxed) }
            if nanoseconds > maximum.load(ordering: .relaxed) { maximum.max(nanoseconds, ordering: .relaxed) }
            total.wrappingAdd(nanoseconds, ordering: .relaxed)
        }

        func reset() {
            minimum.store(.max, ordering: .relaxed)
            maximum.store(0, ordering: .relaxed)
            total.store(0, ordering: .relaxed)
        }

        func snapshot(count: UInt64) -> AudioDurationSummary {
            let low = minimum.load(ordering: .relaxed)
            return AudioDurationSummary(
                observations: count,
                minimumNanoseconds: count == 0 || low == .max ? 0 : low,
                maximumNanoseconds: maximum.load(ordering: .relaxed),
                averageNanoseconds: count == 0 ? 0 : Double(total.load(ordering: .relaxed)) / Double(count)
            )
        }
    }

    final class AudioRuntime: @unchecked Sendable {
        private struct TimestampContinuityState {
            var expectedSampleTime: Float64?
            var previousHostTime: UInt64?
            var previousFrameCount = 0
            var stableSlopeObservations = 0
        }

        private struct TimestampJump {
            var sampleTimeDeltaFrames: Double
            var hostIntervalErrorNanoseconds: Int64
            var precededByStableSlope: Bool
        }

        let channelCount: Int
        let sampleRate: Double

        private let inputChannelOffset: Int
        private let systemSoundInputChannelOffset: Int
        private let callbackFrameExpectation: AggregateCallbackFrameExpectation
        private let maxCallbackFrames: Int
        private var dspTransition: RealtimeEQTransition
        private var activeSystemSoundPreampGains: (left: Float, right: Float)
        private var outputFade: RealtimeOutputFade
        private var outputDeclicker: RealtimeOutputDeclicker
        private var scratchSamples: [Float]
        private var inputTimestampState = TimestampContinuityState()
        private var outputTimestampState = TimestampContinuityState()
        private var lastPairedTimestampJumpHostTime: UInt64?
        private let capturedFrames = Atomic<UInt64>(0)
        private let playedFrames = Atomic<UInt64>(0)
        #if DEBUG
            private let freezePlayedFramesForTesting = Atomic<Bool>(false)
        #endif
        private let playbackUnderrunEvents = Atomic<UInt64>(0)
        private let playbackUnderrunFrames = Atomic<UInt64>(0)
        private let droppedInputFrames = Atomic<UInt64>(0)
        private let saturatedSamples = Atomic<UInt64>(0)
        private let inputTimestampDiscontinuities = Atomic<UInt64>(0)
        private let outputTimestampDiscontinuities = Atomic<UInt64>(0)
        private let pairedTimestampDiscontinuities = Atomic<UInt64>(0)
        private let qualifyingPairedTimestampDiscontinuities = Atomic<UInt64>(0)
        private let lastInputTimestampJumpMilliFrames = Atomic<Int64>(0)
        private let lastOutputTimestampJumpMilliFrames = Atomic<Int64>(0)
        private let lastInputHostIntervalErrorNanoseconds = Atomic<Int64>(0)
        private let lastOutputHostIntervalErrorNanoseconds = Atomic<Int64>(0)
        private let timestampJumpIntervalObservations = Atomic<UInt64>(0)
        private let jumpIntervals = DurationTotals()
        private let maxCaptureCallbackFrames = Atomic<Int>(0)
        private let maxPlaybackCallbackFrames = Atomic<Int>(0)
        private let captureCallbackSizes = RealtimeCallbackSizeTracker()
        private let playbackCallbackSizes = RealtimeCallbackSizeTracker()
        private let renderDeadlineMisses = Atomic<UInt64>(0)
        private let callbackStartStarvations = Atomic<UInt64>(0)
        private let renderOverruns = Atomic<UInt64>(0)
        private var previousRenderStartNanoseconds: UInt64?
        private var previousRenderFrameCount = 0
        private let callbackStartLateness = RealtimeExtremeDurationTracker(publishPhase: 0)
        private let directHeadDuration = RealtimeExtremeDurationTracker(publishPhase: 205)
        private let tailWorkDuration = RealtimeExtremeDurationTracker(publishPhase: 410)
        private let totalRenderDuration = RealtimeExtremeDurationTracker(publishPhase: 615)
        private let completionLateness = RealtimeExtremeDurationTracker(publishPhase: 820)
        private let tailCompletionObservations = Atomic<UInt64>(0)
        private let minimumTailCompletionSlackFrames = Atomic<Int>(Int.max)
        private let tailDeadlineMisses = Atomic<UInt64>(0)
        private let tapToOutputLatencyObservations = Atomic<UInt64>(0)
        private let tapLatency = DurationTotals()
        private let callbackTimingObservations = Atomic<UInt64>(0)
        private let inputAge = DurationTotals()
        private let outputLead = DurationTotals()
        private let outputMutedForTransition = Atomic<Bool>(true)
        private let outputIsMuted = Atomic<Bool>(true)
        private let filtersOffComparisonID = Atomic<UInt64>(0)
        private let programmeComparisonActive = Atomic<Bool>(false)
        private let programmeComparisonReady = Atomic<Bool>(false)
        private let pendingDSPConfigPointer = Atomic<UInt>(0)
        private let retiredDSPConfigHeadPointer = Atomic<UInt>(0)
        private var activeDSPConfigPointer: UInt = 0
        // Only the serialized publisher and off-thread reclamation access these entries. Each
        // live audition slot owns one entry; equal audio configurations share an ID.
        private var auditionConfigurations: [UInt64: (id: UInt64, configuration: EQConfiguration)] = [:]
        private var appliedAudition: AppliedAudition?
        private var nextDSPTransitionID: UInt64 = 0
        private let publishedDSPTransition = Atomic<UInt64>(0)
        private let completedDSPTransitions = Atomic<UInt64>(0)
        private let stopping = Atomic<Bool>(false)
        private let inCallback = Atomic<Bool>(false)
        private let playbackChannelPair = Atomic<UInt64>(
            SystemTapAudioEngine.encodedPlaybackChannelPair(left: 0, right: 1)
        )

        init(
            renderConfiguration: EQRenderConfiguration,
            inputChannelOffset: Int,
            systemSoundInputChannelOffset: Int,
            expectedCallbackFrames: Int,
            maxCallbackFrames: Int
        ) {
            self.channelCount = max(renderConfiguration.configuration.channelCount, 1)
            self.sampleRate = renderConfiguration.configuration.sampleRate
            self.inputChannelOffset = max(inputChannelOffset, 0)
            self.systemSoundInputChannelOffset = max(systemSoundInputChannelOffset, 0)
            self.callbackFrameExpectation = AggregateCallbackFrameExpectation(
                frameCount: expectedCallbackFrames
            )
            self.maxCallbackFrames = maxCallbackFrames
            self.outputFade = RealtimeOutputFade(sampleRate: self.sampleRate)
            self.outputDeclicker = RealtimeOutputDeclicker(
                sampleRate: self.sampleRate,
                channelCount: self.channelCount
            )
            self.scratchSamples = Array(
                repeating: 0,
                count: maxCallbackFrames * self.channelCount
            )
            self.dspTransition = RealtimeEQTransition(
                activeProcessor: EQProcessor(renderConfiguration: renderConfiguration),
                maximumFrameCount: maxCallbackFrames,
                channelCount: self.channelCount,
                sampleRate: self.sampleRate
            )
            self.activeSystemSoundPreampGains = SystemTapAudioEngine.systemSoundPreampGains(
                for: renderConfiguration.configuration
            )
        }

        deinit {
            drainDSPConfigBoxes()
            releaseDSPConfigBox(activeDSPConfigPointer)
        }

        func render(
            inputData: UnsafePointer<AudioBufferList>,
            inputTime: AudioTimeStamp,
            outputData: UnsafeMutablePointer<AudioBufferList>,
            outputTime: AudioTimeStamp
        ) {
            let outputBuffers = UnsafeMutableAudioBufferListPointer(outputData)
            clear(outputBuffers)

            guard !stopping.load(ordering: .acquiring),
                enter(inCallback)
            else {
                return
            }
            let callbackHostTime = AudioGetCurrentHostTime()
            defer {
                inCallback.store(false, ordering: .releasing)
            }

            let inputBuffers = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: inputData)
            )
            guard
                let inputFrameCount = frameCount(
                    inputBuffers,
                    channelOffset: inputChannelOffset,
                    channelCount: channelCount
                ),
                let systemSoundFrameCount = frameCount(
                    inputBuffers,
                    channelOffset: systemSoundInputChannelOffset,
                    channelCount: channelCount
                ),
                let outputFrameCount = frameCount(outputBuffers)
            else {
                return
            }

            let renderStartNanoseconds = AudioConvertHostTimeToNanos(callbackHostTime)
            let previousRenderStart = previousRenderStartNanoseconds
            let expectedEntryIntervalNanoseconds =
                previousRenderStart.map { _ in
                    SystemTapAudioEngine.renderPeriodNanoseconds(
                        frameCount: previousRenderFrameCount,
                        sampleRate: sampleRate
                    )
                } ?? 0
            let entryElapsedNanoseconds =
                previousRenderStart.map {
                    renderStartNanoseconds >= $0 ? renderStartNanoseconds - $0 : 0
                } ?? 0
            let callbackStartLatenessNanoseconds =
                entryElapsedNanoseconds
                    > expectedEntryIntervalNanoseconds
                ? entryElapsedNanoseconds - expectedEntryIntervalNanoseconds
                : 0
            if previousRenderStart != nil {
                callbackStartLateness.record(callbackStartLatenessNanoseconds)
            }
            let entryDeadlineMisses =
                previousRenderStart.map { _ in
                    SystemTapAudioEngine.missedRenderDeadlines(
                        elapsedNanoseconds: entryElapsedNanoseconds,
                        frameCount: previousRenderFrameCount,
                        sampleRate: sampleRate
                    )
                } ?? 0
            previousRenderStartNanoseconds = renderStartNanoseconds
            previousRenderFrameCount = outputFrameCount
            var renderWorkTiming = EQRenderWorkTiming()
            var startupCallbackValidation: AggregateCallbackFrameExpectation.Validation?
            defer {
                let renderEndNanoseconds = AudioConvertHostTimeToNanos(
                    AudioGetCurrentHostTime()
                )
                let totalRenderNanoseconds =
                    renderEndNanoseconds >= renderStartNanoseconds
                    ? renderEndNanoseconds - renderStartNanoseconds
                    : 0
                totalRenderDuration.record(totalRenderNanoseconds)
                if previousRenderStart != nil {
                    let currentPeriodNanoseconds = SystemTapAudioEngine.renderPeriodNanoseconds(
                        frameCount: outputFrameCount,
                        sampleRate: sampleRate
                    )
                    let completionElapsed =
                        callbackStartLatenessNanoseconds
                        .addingReportingOverflow(totalRenderNanoseconds)
                    let completionElapsedNanoseconds =
                        completionElapsed.overflow
                        ? UInt64.max
                        : completionElapsed.partialValue
                    completionLateness.record(
                        completionElapsedNanoseconds > currentPeriodNanoseconds
                            ? completionElapsedNanoseconds - currentPeriodNanoseconds
                            : 0
                    )
                }
                if renderWorkTiming.directHeadHostTicks > 0 {
                    directHeadDuration.record(
                        AudioConvertHostTimeToNanos(renderWorkTiming.directHeadHostTicks)
                    )
                }
                if renderWorkTiming.tailScheduledWorkHostTicks > 0 {
                    tailWorkDuration.record(
                        AudioConvertHostTimeToNanos(renderWorkTiming.tailScheduledWorkHostTicks)
                    )
                }
                if renderWorkTiming.tailCompletionObservations > 0 {
                    tailCompletionObservations.wrappingAdd(
                        renderWorkTiming.tailCompletionObservations,
                        ordering: .relaxed
                    )
                    updateMinimum(
                        minimumTailCompletionSlackFrames,
                        renderWorkTiming.minimumTailCompletionSlackFrames
                    )
                }
                if renderWorkTiming.tailDeadlineMisses > 0 {
                    tailDeadlineMisses.wrappingAdd(
                        renderWorkTiming.tailDeadlineMisses,
                        ordering: .relaxed
                    )
                }
                let executionDeadlineMisses = SystemTapAudioEngine.missedRenderDeadlines(
                    elapsedNanoseconds: totalRenderNanoseconds,
                    frameCount: outputFrameCount,
                    sampleRate: sampleRate
                )
                if let startupCallbackValidation {
                    callbackFrameExpectation.recordCallback(
                        startupCallbackValidation,
                        metDeadlines: entryDeadlineMisses == 0
                            && executionDeadlineMisses == 0
                    )
                }
                if entryDeadlineMisses > 0 {
                    callbackStartStarvations.wrappingAdd(1, ordering: .relaxed)
                }
                if SystemTapAudioEngine.renderOverranPeriod(
                    elapsedNanoseconds: totalRenderNanoseconds,
                    frameCount: outputFrameCount,
                    sampleRate: sampleRate
                ) {
                    renderOverruns.wrappingAdd(1, ordering: .relaxed)
                }
                let missedDeadlines = max(entryDeadlineMisses, executionDeadlineMisses)
                if missedDeadlines > 0 {
                    renderDeadlineMisses.wrappingAdd(
                        1,
                        ordering: .relaxed
                    )
                }
            }

            let timestampsAreStable = recordTimestampContinuity(
                inputTime: inputTime,
                inputFrameCount: inputFrameCount,
                outputTime: outputTime,
                outputFrameCount: outputFrameCount
            )
            startupCallbackValidation = callbackFrameExpectation.validateCallback(
                mainInputFrameCount: inputFrameCount,
                systemSoundInputFrameCount: systemSoundFrameCount,
                outputFrameCount: outputFrameCount,
                timestampsAreStable: timestampsAreStable
            )

            updateMax(maxCaptureCallbackFrames, inputFrameCount)
            updateMax(maxPlaybackCallbackFrames, outputFrameCount)
            captureCallbackSizes.record(inputFrameCount)
            playbackCallbackSizes.record(outputFrameCount)
            capturedFrames.wrappingAdd(UInt64(inputFrameCount), ordering: .relaxed)

            if inputFrameCount < outputFrameCount {
                playbackUnderrunEvents.wrappingAdd(1, ordering: .relaxed)
                playbackUnderrunFrames.wrappingAdd(
                    UInt64(outputFrameCount - inputFrameCount),
                    ordering: .relaxed
                )
            } else if inputFrameCount > outputFrameCount {
                droppedInputFrames.wrappingAdd(
                    UInt64(inputFrameCount - outputFrameCount),
                    ordering: .relaxed
                )
            }

            let frameCount = min(inputFrameCount, outputFrameCount)
            guard frameCount > 0,
                frameCount <= maxCallbackFrames
            else {
                return
            }

            recordCallbackLatency(
                inputTime: inputTime,
                callbackHostTime: callbackHostTime,
                outputTime: outputTime
            )
            prepareDSPAndOutputFade()
            updateProgrammeComparisonSelection()
            let sampleCount = frameCount * channelCount
            scratchSamples.withUnsafeMutableBufferPointer { scratch in
                let samples = UnsafeMutableBufferPointer(
                    start: scratch.baseAddress,
                    count: sampleCount
                )
                SystemTapAudioEngine.copyInputSamples(
                    from: inputBuffers,
                    into: samples,
                    frameCount: frameCount,
                    channelCount: channelCount,
                    sourceChannelOffset: inputChannelOffset
                )

                var transitionResult = dspTransition.processInterleavedWithDiagnostics(
                    samples,
                    frameCount: frameCount,
                    channelCount: channelCount
                )
                renderWorkTiming = transitionResult.workTiming
                if transitionResult.programmeComparison.isActive
                    || programmeComparisonActive.load(ordering: .relaxed)
                {
                    publishProgrammeComparisonSnapshot(
                        transitionResult.programmeComparison
                    )
                }
                if transitionResult.saturatedSamples > 0 {
                    saturatedSamples.wrappingAdd(
                        transitionResult.saturatedSamples,
                        ordering: .relaxed
                    )
                }

                let systemSoundSaturated = SystemTapAudioEngine.mixInputSamples(
                    from: inputBuffers,
                    into: samples,
                    frameCount: frameCount,
                    channelCount: channelCount,
                    sourceChannelOffset: systemSoundInputChannelOffset,
                    preampGains: activeSystemSoundPreampGains,
                    incomingPreampGains: incomingSystemSoundPreampGains(),
                    transition: transitionResult
                )
                if systemSoundSaturated > 0 {
                    saturatedSamples.wrappingAdd(
                        systemSoundSaturated,
                        ordering: .relaxed
                    )
                }

                outputFade.apply(
                    to: samples,
                    frameCount: frameCount,
                    channelCount: channelCount
                )
                outputDeclicker.apply(
                    to: samples,
                    frameCount: frameCount,
                    channelCount: channelCount
                )
                outputIsMuted.store(outputFade.isMuted, ordering: .releasing)

                let channelPair = SystemTapAudioEngine.decodedPlaybackChannelPair(
                    playbackChannelPair.load(ordering: .acquiring)
                )
                SystemTapAudioEngine.copyInterleavedSamples(
                    UnsafeBufferPointer(samples),
                    sourceFrameOffset: 0,
                    destinationFrameOffset: 0,
                    frameCount: frameCount,
                    sourceChannelCount: channelCount,
                    destinationLeftChannel: channelPair.left,
                    destinationRightChannel: channelPair.right,
                    to: outputBuffers
                )
                finishDSPTransition(&transitionResult)
            }
            #if DEBUG
                if !freezePlayedFramesForTesting.load(ordering: .relaxed) {
                    playedFrames.wrappingAdd(UInt64(frameCount), ordering: .relaxed)
                }
            #else
                playedFrames.wrappingAdd(UInt64(frameCount), ordering: .relaxed)
            #endif
        }

        #if DEBUG
            func simulateRenderStallForTesting() {
                freezePlayedFramesForTesting.store(true, ordering: .releasing)
            }
        #endif

        func setOutputMuted(_ muted: Bool) {
            outputMutedForTransition.store(muted, ordering: .releasing)
        }

        func updateExpectedCallbackFrames(appliedFrameCount: UInt32) {
            callbackFrameExpectation.update(appliedFrameCount: appliedFrameCount)
        }

        func beginStartupProbation() {
            callbackFrameExpectation.beginProbation()
        }

        func waitForQualifiedStartup(
            minimumConsecutiveCallbacks: UInt64,
            timeout: TimeInterval
        ) -> UInt64 {
            let deadline =
                DispatchTime.now().uptimeNanoseconds
                + UInt64(max(timeout, 0) * 1_000_000_000)
            while callbackFrameExpectation.validCallbackStreak
                < minimumConsecutiveCallbacks,
                DispatchTime.now().uptimeNanoseconds < deadline, !Task.isCancelled
            {
                Thread.sleep(forTimeInterval: 0.001)
            }
            return callbackFrameExpectation.validCallbackStreak
        }

        func markStopping() {
            stopping.store(true, ordering: .releasing)
            outputMutedForTransition.store(true, ordering: .releasing)
        }

        func fadeOutForStop() {
            outputMutedForTransition.store(true, ordering: .releasing)
            // A disconnected route may no longer deliver callbacks, so never wait indefinitely.
            let timeout =
                DispatchTime.now().uptimeNanoseconds
                + UInt64((RealtimeOutputFade.durationSeconds + 0.02) * 1_000_000_000)
            while !outputIsMuted.load(ordering: .acquiring),
                DispatchTime.now().uptimeNanoseconds < timeout
            {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }

        func setPlaybackChannelPair(left: Int, right: Int) {
            playbackChannelPair.store(
                SystemTapAudioEngine.encodedPlaybackChannelPair(left: left, right: right),
                ordering: .releasing
            )
        }

        func resetMetrics() {
            capturedFrames.store(0, ordering: .relaxed)
            playedFrames.store(0, ordering: .relaxed)
            playbackUnderrunEvents.store(0, ordering: .relaxed)
            playbackUnderrunFrames.store(0, ordering: .relaxed)
            droppedInputFrames.store(0, ordering: .relaxed)
            saturatedSamples.store(0, ordering: .relaxed)
            inputTimestampDiscontinuities.store(0, ordering: .relaxed)
            outputTimestampDiscontinuities.store(0, ordering: .relaxed)
            pairedTimestampDiscontinuities.store(0, ordering: .relaxed)
            qualifyingPairedTimestampDiscontinuities.store(0, ordering: .relaxed)
            lastInputTimestampJumpMilliFrames.store(0, ordering: .relaxed)
            lastOutputTimestampJumpMilliFrames.store(0, ordering: .relaxed)
            lastInputHostIntervalErrorNanoseconds.store(0, ordering: .relaxed)
            lastOutputHostIntervalErrorNanoseconds.store(0, ordering: .relaxed)
            timestampJumpIntervalObservations.store(0, ordering: .relaxed)
            jumpIntervals.reset()
            maxCaptureCallbackFrames.store(0, ordering: .relaxed)
            maxPlaybackCallbackFrames.store(0, ordering: .relaxed)
            captureCallbackSizes.reset()
            playbackCallbackSizes.reset()
            renderDeadlineMisses.store(0, ordering: .relaxed)
            callbackStartStarvations.store(0, ordering: .relaxed)
            renderOverruns.store(0, ordering: .relaxed)
            callbackStartLateness.reset()
            directHeadDuration.reset()
            tailWorkDuration.reset()
            totalRenderDuration.reset()
            completionLateness.reset()
            tailCompletionObservations.store(0, ordering: .relaxed)
            minimumTailCompletionSlackFrames.store(Int.max, ordering: .relaxed)
            tailDeadlineMisses.store(0, ordering: .relaxed)
            tapToOutputLatencyObservations.store(0, ordering: .relaxed)
            tapLatency.reset()
            callbackTimingObservations.store(0, ordering: .relaxed)
            inputAge.reset()
            outputLead.reset()
        }

        func snapshotMetrics() -> AudioEngineMetrics {
            let timingObservations = callbackTimingObservations.load(ordering: .relaxed)
            let tailCompletions = tailCompletionObservations.load(ordering: .relaxed)
            let minimumTailSlack = minimumTailCompletionSlackFrames.load(ordering: .relaxed)
            return AudioEngineMetrics(
                capturedFrames: capturedFrames.load(ordering: .relaxed),
                playedFrames: playedFrames.load(ordering: .relaxed),
                playbackUnderrunEvents: playbackUnderrunEvents.load(ordering: .relaxed),
                playbackUnderrunFrames: playbackUnderrunFrames.load(ordering: .relaxed),
                droppedInputFrames: droppedInputFrames.load(ordering: .relaxed),
                saturatedSamples: saturatedSamples.load(ordering: .relaxed),
                inputTimestampDiscontinuities: inputTimestampDiscontinuities.load(ordering: .relaxed),
                outputTimestampDiscontinuities: outputTimestampDiscontinuities.load(ordering: .relaxed),
                pairedTimestampDiscontinuities: pairedTimestampDiscontinuities.load(ordering: .relaxed),
                qualifyingPairedTimestampDiscontinuities:
                    qualifyingPairedTimestampDiscontinuities.load(ordering: .relaxed),
                lastInputTimestampJumpFrames:
                    Double(lastInputTimestampJumpMilliFrames.load(ordering: .relaxed)) / 1_000,
                lastOutputTimestampJumpFrames:
                    Double(lastOutputTimestampJumpMilliFrames.load(ordering: .relaxed)) / 1_000,
                lastInputHostIntervalErrorNanoseconds:
                    lastInputHostIntervalErrorNanoseconds.load(ordering: .relaxed),
                lastOutputHostIntervalErrorNanoseconds:
                    lastOutputHostIntervalErrorNanoseconds.load(ordering: .relaxed),
                timestampJumpInterval: jumpIntervals.snapshot(
                    count: timestampJumpIntervalObservations.load(ordering: .relaxed)),
                maximumCaptureCallbackFrames: maxCaptureCallbackFrames.load(ordering: .relaxed),
                maximumPlaybackCallbackFrames: maxPlaybackCallbackFrames.load(ordering: .relaxed),
                captureCallbackSizeObservations: captureCallbackSizes.snapshot(),
                playbackCallbackSizeObservations: playbackCallbackSizes.snapshot(),
                renderDeadlineMisses: renderDeadlineMisses.load(ordering: .relaxed),
                callbackStartStarvations: callbackStartStarvations.load(ordering: .relaxed),
                renderOverruns: renderOverruns.load(ordering: .relaxed),
                tapToOutputLatency: tapLatency.snapshot(
                    count: tapToOutputLatencyObservations.load(ordering: .relaxed)),
                inputAge: inputAge.snapshot(count: timingObservations),
                outputLead: outputLead.snapshot(count: timingObservations),
                renderTiming: AudioRenderTimingMetrics(
                    callbackStartLateness: callbackStartLateness.snapshot(),
                    directHead: directHeadDuration.snapshot(),
                    tailWork: tailWorkDuration.snapshot(),
                    totalRender: totalRenderDuration.snapshot(),
                    completionLateness: completionLateness.snapshot(),
                    tailCompletionObservations: tailCompletions,
                    minimumTailCompletionSlackFrames:
                        tailCompletions == 0 || minimumTailSlack == Int.max ? 0 : minimumTailSlack,
                    tailDeadlineMisses: tailDeadlineMisses.load(ordering: .relaxed)
                )
            )
        }

        @discardableResult
        func publishPendingDSPConfig(
            _ processor: consuming EQProcessor, for purpose: DSPPublication
        ) -> DSPTransitionProgress.Target {
            drainRetiredDSPConfigBoxes()
            let target = nextDSPTransitionTarget()
            let configuration = processor.configuration
            let matchingID = auditionConfigurations.values.first { $0.configuration == configuration }?.id
            let audition: AuditionAction
            switch purpose {
            case .compare:
                let id = matchingID ?? target.id
                auditionConfigurations[target.id] = (id, configuration)
                audition = .begin(id)
            case .activate:
                appliedAudition = matchingID.map { AppliedAudition(audioID: $0, activationID: target.id) }
                audition = appliedAudition.map(AuditionAction.apply) ?? .none
            case .restore:
                // Done may replace a queued second Compare before the first Apply is rendered.
                // Only an audition that predates that Apply may continue toward the saved bank.
                if let appliedAudition, appliedAudition.audioID == matchingID {
                    audition = .apply(appliedAudition)
                } else {
                    audition = .none
                }
            }
            let pointer = UnsafeMutablePointer<PreparedDSPConfigSlot>.allocate(capacity: 1)
            pointer.initialize(
                to: PreparedDSPConfigSlot(
                    processor: consume processor, transitionID: target.id, audition: audition))
            let rawPointer = UInt(bitPattern: pointer)
            let oldPointer = pendingDSPConfigPointer.exchange(
                rawPointer,
                ordering: .acquiringAndReleasing
            )
            publishedDSPTransition.store(target.id, ordering: .releasing)
            releaseDSPConfigBox(oldPointer)
            return target
        }

        func setProgrammeComparisonSelection(
            _ selection: EQProgrammeComparisonSelection
        ) {
            let id = selection == .reference ? publishedDSPTransition.load(ordering: .acquiring) : 0
            filtersOffComparisonID.store(id, ordering: .releasing)
        }

        func dspTransitionProgress() -> DSPTransitionProgress {
            DSPTransitionProgress(
                published: publishedDSPTransition.load(ordering: .acquiring),
                completed: completedDSPTransitions.load(ordering: .acquiring)
            )
        }

        func snapshotProgrammeComparison() -> EQProgrammeComparisonSnapshot {
            EQProgrammeComparisonSnapshot(
                isActive: programmeComparisonActive.load(ordering: .acquiring),
                isReady: programmeComparisonReady.load(ordering: .acquiring),
                selection: selectedProgrammeComparisonBranch()
            )
        }

        private func nextDSPTransitionTarget() -> DSPTransitionProgress.Target {
            nextDSPTransitionID &+= 1
            return DSPTransitionProgress.Target(id: nextDSPTransitionID)
        }

        func drainDSPConfigBoxes() {
            releaseDSPConfigBox(
                pendingDSPConfigPointer.exchange(0, ordering: .acquiringAndReleasing)
            )
            drainRetiredDSPConfigBoxes()
        }

        private func drainRetiredDSPConfigBoxes() {
            var rawPointer = retiredDSPConfigHeadPointer.exchange(
                0,
                ordering: .acquiringAndReleasing
            )
            while rawPointer != 0 {
                guard let pointer = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: rawPointer) else {
                    return
                }
                let nextPointer = pointer.pointee.nextRetiredPointer
                pointer.pointee.nextRetiredPointer = 0
                releaseDSPConfigBox(rawPointer)
                rawPointer = nextPointer
            }
        }

        private func beginPendingDSPTransitionIfPossible() {
            guard !dspTransition.isTransitioning || dspTransition.isEnteringComparison,
                pendingDSPConfigPointer.load(ordering: .acquiring) != 0
            else { return }
            // Only the owner of the claimed slot can inspect its intent. A newer publication
            // can replace a queued slot at any point, including while a rewind is in progress.
            let rawPointer = pendingDSPConfigPointer.exchange(0, ordering: .acquiringAndReleasing)
            guard let pointer = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: rawPointer) else { return }

            if let entering = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: activeDSPConfigPointer) {
                if case .apply(let requested) = pointer.pointee.audition,
                    case .begin(let current) = entering.pointee.audition, requested.audioID == current,
                    entering.pointee.transitionID < requested.activationID
                {
                    dspTransition.applyIncomingComparison()
                    // The running bank already owns the matching filter history. Its Apply slot
                    // now owns retirement and the completion ID, including reclamation of its unused copy.
                    pushRetiredDSPConfigBox(activeDSPConfigPointer)
                    activeDSPConfigPointer = rawPointer
                    return
                }
                guard dspTransition.canWithdrawIncomingComparison else {
                    dspTransition.reverseComparisonEntry()
                    let restored = pendingDSPConfigPointer.compareExchange(
                        expected: 0, desired: rawPointer, ordering: .acquiringAndReleasing)
                    if !restored.exchanged { pushRetiredDSPConfigBox(rawPointer) }
                    return
                }
                dspTransition.withdrawIncomingComparison(into: &entering.pointee.processor)
                pushRetiredDSPConfigBox(activeDSPConfigPointer)
                activeDSPConfigPointer = 0
            }
            let didBegin: Bool
            if case .begin = pointer.pointee.audition {
                didBegin = dspTransition.beginProgrammeComparison(equalizedProcessor: &pointer.pointee.processor)
            } else {
                didBegin = dspTransition.beginTransition(to: &pointer.pointee.processor)
            }
            guard didBegin else {
                pushRetiredDSPConfigBox(rawPointer)
                return
            }
            activeDSPConfigPointer = rawPointer
        }

        private func finishDSPTransition(_ result: inout EQTransitionRenderResult) {
            guard result.retiredProcessor != nil else { return }
            // Every adopted bank retains its publication slot until the retired processor returns.
            precondition(activeDSPConfigPointer != 0)
            let rawPointer = activeDSPConfigPointer
            activeDSPConfigPointer = 0
            let pointer = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: rawPointer)!
            let transitionID = pointer.pointee.transitionID
            pointer.pointee.retiredProcessor = result.retiredProcessor.take()
            if result.completedTransition { activeSystemSoundPreampGains = pointer.pointee.systemSoundPreampGains }
            pushRetiredDSPConfigBox(rawPointer)
            if result.completedTransition { completedDSPTransitions.store(transitionID, ordering: .releasing) }
        }

        private func selectedProgrammeComparisonBranch() -> EQProgrammeComparisonSelection {
            let id = filtersOffComparisonID.load(ordering: .acquiring)
            return id != 0 && id == publishedDSPTransition.load(ordering: .acquiring) ? .reference : .equalized
        }

        private func updateProgrammeComparisonSelection() {
            guard dspTransition.isProgrammeComparisonActive else { return }
            let published = publishedDSPTransition.load(ordering: .acquiring)
            let slot = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: activeDSPConfigPointer)
            let audition = slot?.pointee.transitionID ?? completedDSPTransitions.load(ordering: .relaxed)
            guard audition == published else { return }
            let filtersOff = filtersOffComparisonID.load(ordering: .acquiring) == audition
            // A picker event belongs to the published session, including while its slot waits
            // for adoption. A later selection cannot retarget an older bank that is finishing.
            guard publishedDSPTransition.load(ordering: .acquiring) == published else { return }
            dspTransition.setProgrammeComparisonSelection(filtersOff ? .reference : .equalized)
        }

        private func publishProgrammeComparisonSnapshot(
            _ snapshot: EQProgrammeComparisonSnapshot
        ) {
            programmeComparisonActive.store(snapshot.isActive, ordering: .releasing)
            programmeComparisonReady.store(snapshot.isReady, ordering: .releasing)
        }

        private func incomingSystemSoundPreampGains() -> (left: Float, right: Float)? {
            guard activeDSPConfigPointer != 0,
                let pointer = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: activeDSPConfigPointer)
            else {
                return nil
            }
            return pointer.pointee.systemSoundPreampGains
        }

        private func prepareDSPAndOutputFade() {
            beginPendingDSPTransitionIfPossible()
            outputFade.setMuted(outputMutedForTransition.load(ordering: .acquiring))
        }

        private func pushRetiredDSPConfigBox(_ rawPointer: UInt) {
            guard rawPointer != 0,
                let pointer = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: rawPointer)
            else {
                return
            }
            var head = retiredDSPConfigHeadPointer.load(ordering: .acquiring)
            while true {
                pointer.pointee.nextRetiredPointer = head
                let result = retiredDSPConfigHeadPointer.compareExchange(
                    expected: head,
                    desired: rawPointer,
                    ordering: .acquiringAndReleasing
                )
                if result.exchanged {
                    return
                }
                head = result.original
            }
        }

        private func releaseDSPConfigBox(_ rawPointer: UInt) {
            guard rawPointer != 0,
                let pointer = UnsafeMutablePointer<PreparedDSPConfigSlot>(bitPattern: rawPointer)
            else {
                return
            }
            if case .begin = pointer.pointee.audition {
                auditionConfigurations[pointer.pointee.transitionID] = nil
            }
            pointer.deinitialize(count: 1)
            pointer.deallocate()
        }

        private func frameCount(_ buffers: UnsafeMutableAudioBufferListPointer) -> Int? {
            guard let buffer = buffers.first(where: { $0.mData != nil }),
                validatedByteCount(for: buffer) != nil
            else {
                return buffers.allSatisfy { $0.mData == nil } ? 0 : nil
            }
            let channels = Int(buffer.mNumberChannels)
            let frames = Int(buffer.mDataByteSize) / (channels * MemoryLayout<Float>.stride)
            return frames <= maxCallbackFrames ? frames : nil
        }

        private func frameCount(
            _ buffers: UnsafeMutableAudioBufferListPointer,
            channelOffset: Int,
            channelCount: Int
        ) -> Int? {
            guard channelOffset >= 0,
                channelCount > 0
            else {
                return nil
            }

            let requestedChannels = channelOffset..<(channelOffset + channelCount)
            var currentChannelOffset = 0
            var coveredChannelCount = 0
            var minimumFrameCount = maxCallbackFrames

            for buffer in buffers {
                let channels = Int(buffer.mNumberChannels)
                guard channels > 0,
                    channels <= CoreAudioDeviceQuery.maxChannelCount
                else {
                    return nil
                }
                let bufferChannels = currentChannelOffset..<(currentChannelOffset + channels)
                let coveredChannels = bufferChannels.clamped(to: requestedChannels)
                if !coveredChannels.isEmpty {
                    guard let byteCount = validatedByteCount(for: buffer) else {
                        return buffer.mData == nil ? 0 : nil
                    }
                    coveredChannelCount += coveredChannels.count
                    minimumFrameCount = min(
                        minimumFrameCount,
                        byteCount / (channels * MemoryLayout<Float>.stride)
                    )
                }
                currentChannelOffset = bufferChannels.upperBound
            }

            guard coveredChannelCount == channelCount else {
                return nil
            }
            return minimumFrameCount
        }

        private func recordTimestampContinuity(
            inputTime: AudioTimeStamp,
            inputFrameCount: Int,
            outputTime: AudioTimeStamp,
            outputFrameCount: Int
        ) -> Bool {
            let inputJump = recordTimestampContinuity(
                time: inputTime,
                frameCount: inputFrameCount,
                state: &inputTimestampState,
                discontinuities: inputTimestampDiscontinuities
            )
            let outputJump = recordTimestampContinuity(
                time: outputTime,
                frameCount: outputFrameCount,
                state: &outputTimestampState,
                discontinuities: outputTimestampDiscontinuities
            )

            if let inputJump {
                lastInputTimestampJumpMilliFrames.store(
                    Self.milliFrames(inputJump.sampleTimeDeltaFrames),
                    ordering: .relaxed
                )
                lastInputHostIntervalErrorNanoseconds.store(
                    inputJump.hostIntervalErrorNanoseconds,
                    ordering: .relaxed
                )
            }
            if let outputJump {
                lastOutputTimestampJumpMilliFrames.store(
                    Self.milliFrames(outputJump.sampleTimeDeltaFrames),
                    ordering: .relaxed
                )
                lastOutputHostIntervalErrorNanoseconds.store(
                    outputJump.hostIntervalErrorNanoseconds,
                    ordering: .relaxed
                )
            }
            if inputJump != nil, outputJump != nil {
                outputDeclicker.markDiscontinuity()
                recordPairedTimestampJump(inputTime: inputTime, outputTime: outputTime)
                if !outputMutedForTransition.load(ordering: .relaxed),
                    inputJump?.precededByStableSlope == true,
                    outputJump?.precededByStableSlope == true
                {
                    qualifyingPairedTimestampDiscontinuities.wrappingAdd(
                        1,
                        ordering: .relaxed
                    )
                }
            }
            return inputJump == nil && outputJump == nil
                && inputTimestampState.stableSlopeObservations >= 8
                && outputTimestampState.stableSlopeObservations >= 8
        }

        private func recordTimestampContinuity(
            time: AudioTimeStamp,
            frameCount: Int,
            state: inout TimestampContinuityState,
            discontinuities: borrowing Atomic<UInt64>
        ) -> TimestampJump? {
            let hostIntervalError = hostIntervalErrorNanoseconds(
                time: time,
                state: state
            )
            let precededByStableSlope = state.stableSlopeObservations >= 8
            if time.mFlags.contains(.hostTimeValid) {
                state.previousHostTime = time.mHostTime
                state.previousFrameCount = frameCount
            } else {
                state.previousHostTime = nil
                state.previousFrameCount = 0
            }

            guard time.mFlags.contains(.sampleTimeValid),
                time.mSampleTime.isFinite
            else {
                state.expectedSampleTime = nil
                state.stableSlopeObservations = 0
                return nil
            }
            let sampleTimeDelta = state.expectedSampleTime.map {
                time.mSampleTime - $0
            }
            state.expectedSampleTime = time.mSampleTime + Float64(frameCount)

            if let sampleTimeDelta, abs(sampleTimeDelta) >= 0.5 {
                state.stableSlopeObservations = 0
                discontinuities.wrappingAdd(1, ordering: .relaxed)
                return TimestampJump(
                    sampleTimeDeltaFrames: sampleTimeDelta,
                    hostIntervalErrorNanoseconds: hostIntervalError ?? 0,
                    precededByStableSlope: precededByStableSlope
                )
            }
            if timestampSlopeAgrees(
                time: time,
                frameCount: frameCount,
                sampleTimeDelta: sampleTimeDelta,
                hostIntervalErrorNanoseconds: hostIntervalError
            ) {
                state.stableSlopeObservations = min(
                    state.stableSlopeObservations + 1,
                    8
                )
            } else {
                state.stableSlopeObservations = 0
            }
            return nil
        }

        private func timestampSlopeAgrees(
            time: AudioTimeStamp,
            frameCount: Int,
            sampleTimeDelta: Double?,
            hostIntervalErrorNanoseconds: Int64?
        ) -> Bool {
            guard frameCount > 0,
                time.mFlags.contains(.sampleTimeValid),
                time.mFlags.contains(.hostTimeValid),
                let sampleTimeDelta,
                let hostIntervalErrorNanoseconds
            else {
                return false
            }
            return SystemTapAudioEngine.timestampSlopeAgrees(
                frameCount: frameCount,
                sampleRate: sampleRate,
                sampleTimeDeltaFrames: sampleTimeDelta,
                hostIntervalErrorNanoseconds: hostIntervalErrorNanoseconds,
                rateScalar: time.mRateScalar,
                rateScalarIsValid: time.mFlags.contains(.rateScalarValid)
            )
        }

        private func hostIntervalErrorNanoseconds(
            time: AudioTimeStamp,
            state: TimestampContinuityState
        ) -> Int64? {
            guard time.mFlags.contains(.hostTimeValid),
                let previousHostTime = state.previousHostTime,
                state.previousFrameCount > 0,
                let actualInterval = Self.signedHostIntervalNanoseconds(
                    from: previousHostTime,
                    to: time.mHostTime
                )
            else {
                return nil
            }
            let expectedInterval = Self.clampedInt64(
                Double(state.previousFrameCount) * 1_000_000_000 / sampleRate
            )
            let subtraction = actualInterval.subtractingReportingOverflow(expectedInterval)
            if subtraction.overflow {
                return actualInterval < 0 ? .min : .max
            }
            return subtraction.partialValue
        }

        private func recordPairedTimestampJump(
            inputTime: AudioTimeStamp,
            outputTime: AudioTimeStamp
        ) {
            pairedTimestampDiscontinuities.wrappingAdd(1, ordering: .relaxed)
            let hostTime: UInt64?
            if outputTime.mFlags.contains(.hostTimeValid) {
                hostTime = outputTime.mHostTime
            } else if inputTime.mFlags.contains(.hostTimeValid) {
                hostTime = inputTime.mHostTime
            } else {
                hostTime = nil
            }
            guard let hostTime else {
                lastPairedTimestampJumpHostTime = nil
                return
            }
            defer {
                lastPairedTimestampJumpHostTime = hostTime
            }
            guard let previousHostTime = lastPairedTimestampJumpHostTime,
                hostTime >= previousHostTime
            else {
                return
            }
            let interval = AudioConvertHostTimeToNanos(hostTime - previousHostTime)
            jumpIntervals.record(interval)
            timestampJumpIntervalObservations.wrappingAdd(1, ordering: .relaxed)
        }

        private static func milliFrames(_ frames: Double) -> Int64 {
            clampedInt64(frames * 1_000)
        }

        private static func clampedInt64(_ value: Double) -> Int64 {
            guard value.isFinite else {
                return 0
            }
            if value >= Double(Int64.max) {
                return .max
            }
            if value <= Double(Int64.min) {
                return .min
            }
            return Int64(value.rounded())
        }

        private static func signedHostIntervalNanoseconds(
            from start: UInt64,
            to end: UInt64
        ) -> Int64? {
            let magnitude =
                end >= start
                ? AudioConvertHostTimeToNanos(end - start)
                : AudioConvertHostTimeToNanos(start - end)
            guard magnitude <= UInt64(Int64.max) else {
                return nil
            }
            return end >= start ? Int64(magnitude) : -Int64(magnitude)
        }

        private func validatedByteCount(for buffer: AudioBuffer) -> Int? {
            guard buffer.mData != nil else {
                return nil
            }
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0,
                channels <= CoreAudioDeviceQuery.maxChannelCount
            else {
                return nil
            }
            let bytesPerFrame = channels * MemoryLayout<Float>.stride
            let byteCount = Int(buffer.mDataByteSize)
            guard byteCount >= 0,
                byteCount % bytesPerFrame == 0,
                byteCount / bytesPerFrame <= maxCallbackFrames
            else {
                return nil
            }
            return byteCount
        }

        private func clear(_ buffers: UnsafeMutableAudioBufferListPointer) {
            for buffer in buffers {
                guard let data = buffer.mData,
                    let byteCount = validatedByteCount(for: buffer)
                else {
                    continue
                }
                data.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
            }
        }

        private func updateMax(_ counter: borrowing Atomic<Int>, _ value: Int) {
            if value > counter.load(ordering: .relaxed) {
                counter.max(value, ordering: .relaxed)
            }
        }

        private func recordCallbackLatency(
            inputTime: AudioTimeStamp,
            callbackHostTime: UInt64,
            outputTime: AudioTimeStamp
        ) {
            guard
                let latency = SystemTapAudioEngine.tapToOutputLatencyNanoseconds(
                    inputTime: inputTime,
                    outputTime: outputTime
                )
            else {
                return
            }
            tapLatency.record(latency)
            tapToOutputLatencyObservations.wrappingAdd(1, ordering: .relaxed)

            guard
                let timing = SystemTapAudioEngine.callbackTimingNanoseconds(
                    inputTime: inputTime,
                    callbackHostTime: callbackHostTime,
                    outputTime: outputTime
                )
            else {
                return
            }
            inputAge.record(timing.inputAge)
            outputLead.record(timing.outputLead)
            callbackTimingObservations.wrappingAdd(1, ordering: .relaxed)
        }

        private func updateMinimum(
            _ counter: borrowing Atomic<Int>,
            _ value: Int
        ) {
            if value < counter.load(ordering: .relaxed) {
                counter.min(value, ordering: .relaxed)
            }
        }

        private func enter(_ gate: borrowing Atomic<Bool>) -> Bool {
            gate.compareExchange(
                expected: false,
                desired: true,
                ordering: .acquiringAndReleasing
            ).exchanged
        }
    }

    private let control = Mutex(ControlState())
    private let topologyOperation = Mutex(())
    private let cleanupLedger = CoreAudioResourceCleanupLedger()

    public var state: AudioEngineState { control.withLock { $0.state } }
    public var status: AudioEngineStatus { control.withLock { $0.status } }

    public init() {}

    deinit {
        stop()
    }

    public func aggregateRouteFingerprint(
        for output: AudioOutputDevice
    ) throws -> AggregateAudioRouteFingerprint? {
        let route = try resolveChannelLayout(for: CoreAudioDeviceQuery.outputDevice(id: output.id))
        return AggregateAudioRouteFingerprint(
            outputDeviceUID: route.output.uid, nativeOutputStreamIndex: route.outputStreamIndex,
            nominalSampleRate: route.output.nominalSampleRate)
    }

    public var holdsProcessingMute: Bool {
        control.withLock { $0.processingMute != nil }
    }

    public func start(output: AudioOutputDevice, profile: EQProfile) throws {
        try topologyOperation.withLock { _ in
            try startProtectedAggregate(output: output, profile: profile)
        }
    }

    private func startProtectedAggregate(output: AudioOutputDevice, profile: EQProfile) throws {
        try Task.checkCancellation()
        do {
            try acquireProcessingMute()
            try requireCompletedCoreAudioCleanup(operation: "rebuild the protected output")
            try Self.validateDefaultOutput(output)
            let coldStart = control.withLock { $0.active?.runtime == nil }
            let headset = output.requiresHeadsetClockQualification
            if headset {
                stopCombinedResourcesSerialized()
            }
            let start = {
                try self.startCombinedAggregate(
                    output: output, profile: profile, usePhysicalFirstOrdering: coldStart && !headset,
                    validateBeforeActivation: {
                        try Self.validateDefaultOutput(output)
                        #if DEBUG
                            if self.rejectProtectedStartup.load(ordering: .acquiring) {
                                throw AudioEngineInternalError(message: "Startup rejected by the debug test.")
                            }
                        #endif
                    }
                )
            }
            if headset {
                try withQualifiedHeadsetClock(output, start: start)
            } else {
                try start()
            }
        } catch {
            stopCombinedResourcesSerialized()
            _ = recordFailure(error, detachActive: false)
            throw error
        }
    }

    static func validateDefaultOutput(
        _ expected: AudioOutputDevice,
        lookup: () throws -> AudioOutputDevice = CoreAudioDeviceQuery.defaultOutputDevice
    ) throws {
        try Task.checkCancellation()
        let current = try lookup()
        guard current.matchesRenderRoute(expected) else {
            throw AudioDeviceAvailabilityError.defaultOutputChanged(current)
        }
    }

    // The headset may advertise its new rate while its sample counter still advances
    // at the previous rate. Keep its clock running through aggregate qualification.
    private func withQualifiedHeadsetClock(_ output: AudioOutputDevice, start: () throws -> Void) throws {
        let observer = try createSilentIOProc(on: output.id)
        defer {
            cleanupLedger.dispose(
                .init(
                    operation: "remove headset clock observer",
                    ioProcs: [
                        .init(deviceID: output.id, ioProcID: observer)
                    ]))
        }
        try disableAllInputStreams(deviceID: output.id, ioProcID: observer)
        try checkOSStatus(AudioDeviceStart(output.id, observer), operation: "Start headset clock observer")
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            try Self.validateDefaultOutput(output)
            if (try? Self.deviceClockSlopeIsStable(
                deviceID: output.id, nominalSampleRate: output.nominalSampleRate,
                observationDuration: Self.headsetClockProbeDuration
            )) == true {
                try Self.validateDefaultOutput(output)
                try start()
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while ContinuousClock.now < deadline
        throw AudioEngineInternalError(message: "The headset clock did not settle at its advertised sample rate.")
    }

    private func acquireProcessingMute() throws {
        guard !holdsProcessingMute else { return }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [try currentAudioProcessObjectID()])
        description.name = "GlassEQ Processing Mute"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var tap = AudioObjectID(kAudioObjectUnknown)
        try checkOSStatus(
            AudioHardwareCreateProcessTap(description, &tap),
            operation: "AudioHardwareCreateProcessTap(processing mute)")
        var resources = CoreAudioResourceCleanupLedger.PendingResources(
            operation: "release processing mute", tapIDs: [tap])
        do {
            let uid = try CoreAudioDeviceQuery.getStringProperty(
                objectID: tap, selector: kAudioTapPropertyUID, scope: kAudioObjectPropertyScopeGlobal
            )
            let composition: [String: Any] = [
                kAudioAggregateDeviceUIDKey: "com.glasseq.aggregate.\(UUID().uuidString)",
                kAudioAggregateDeviceNameKey: "GlassEQ Processing Mute",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid]],
            ]
            var device = AudioObjectID(kAudioObjectUnknown)
            try checkOSStatus(
                AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device),
                operation: "Create processing mute device")
            resources.aggregateDeviceIDs.append(device)
            let proc = try createSilentIOProc(on: device)
            resources.ioProcs.append(.init(deviceID: device, ioProcID: proc))
            try checkOSStatus(AudioDeviceStart(device, proc), operation: "AudioDeviceStart(processing mute tap)")
            control.withLock { $0.processingMute = resources }
        } catch {
            cleanupLedger.dispose(resources)
            throw error
        }
    }

    private func createSilentIOProc(on device: AudioObjectID) throws -> AudioDeviceIOProcID {
        var proc: AudioDeviceIOProcID?
        try checkOSStatus(
            // HAL supplies zero-filled PCM output. Keeping the callback empty also avoids reading any input.
            AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, _, _, _, _ in },
            operation: "Create silent IOProc"
        )
        guard let proc else { throw AudioEngineInternalError(message: "Core Audio did not create the silent IOProc.") }
        return proc
    }

    public func suspendRenderer() throws {
        try topologyOperation.withLock { _ in
            try acquireProcessingMute()
            stopCombinedResourcesSerialized()
        }
    }

    #if DEBUG
        private let rejectProtectedStartup = Atomic<Bool>(false)

        public func setRejectProtectedStartupForTesting(_ reject: Bool) {
            rejectProtectedStartup.store(reject, ordering: .releasing)
        }
    #endif

    private func startCombinedAggregate(
        output: AudioOutputDevice,
        profile: EQProfile,
        usePhysicalFirstOrdering: Bool = false,
        validateBeforeActivation: () throws -> Void
    ) throws {
        let requestedFrameSize = control.withLock { $0.preferredAggregateBufferFrameSize }
        let attemptFrameSizes = Self.startupAttemptFrameSizes(
            requestedFrameSize: requestedFrameSize
        )
        try Self.runCombinedStartupAttempts(
            frameSizes: attemptFrameSizes,
            attempt: { frameSize in
                try startCombinedAggregateAttempt(
                    output: output,
                    profile: profile,
                    targetFrameSize: frameSize,
                    usePhysicalFirstOrdering: usePhysicalFirstOrdering,
                    validateBeforeActivation: validateBeforeActivation
                )
            },
            waitBeforeRetry: {
                Thread.sleep(forTimeInterval: 0.05)
            }
        )
    }

    private func startCombinedAggregateAttempt(
        output: AudioOutputDevice,
        profile: EQProfile,
        targetFrameSize: UInt32,
        usePhysicalFirstOrdering: Bool,
        validateBeforeActivation: () throws -> Void
    ) throws {
        control.withLock { state in
            state.status = .starting
        }

        var taps: CombinedTapSet?
        var preparedAggregate: PreparedCombinedAggregate?
        do {
            let route = try prepareCombinedRoute(output: output)
            let previous = control.withLock { state in
                state.state = .stopped
                return detachActiveRenderer(&state)
            }
            if let previous {
                disposeDetachedCombinedAggregate(previous.renderer)
                if Self.combinedTapMatchesRoute(
                    existingOutputUID: previous.taps.outputUID,
                    existingOutputStreamIndex: previous.taps.outputStreamIndex,
                    existingNominalSampleRate: previous.taps.outputNominalSampleRate,
                    output: route.output, outputStreamIndex: route.outputStreamIndex
                ) {
                    taps = previous.taps
                } else {
                    destroyTapSet(previous.taps)
                }
            }
            try requireCompletedCoreAudioCleanup(operation: "replace the combined audio route")
            let selectedTaps = try taps ?? createSystemTaps(output: route.output, streamIndex: route.outputStreamIndex)
            taps = selectedTaps
            let prepared = try prepareCombinedAggregate(
                taps: selectedTaps, route: route, profile: profile, targetFrameSize: targetFrameSize,
                physicalFirst: usePhysicalFirstOrdering)
            preparedAggregate = prepared

            if !usePhysicalFirstOrdering {
                try startAggregateIO(device: prepared.deviceID, proc: prepared.ioProcID, ordering: "combined")
            }
            try qualifyAndActivate(prepared, validateBeforeActivation: validateBeforeActivation)

            control.withLock { state in
                state.active = prepared
                state.state = .running(output: prepared.output)
                state.status = .running(output: prepared.output)
            }
            preparedAggregate = nil
        } catch {
            if let previous = recordFailure(error, detachActive: true) {
                // Route discovery failed before this attempt took ownership of the old renderer.
                disposeDetachedCombinedAggregate(previous.renderer)
                destroyTapSet(previous.taps)
            }
            if let preparedAggregate { disposeDetachedCombinedAggregate(preparedAggregate.resources) }
            if let taps { destroyTapSet(taps) }
            throw error
        }
    }

    private func recordFailure(
        _ error: Error, detachActive: Bool
    ) -> (renderer: DetachedCombinedAggregate, taps: CombinedTapSet)? {
        let status = Self.status(from: error)
        let description: String =
            switch status {
            case .permissionRequired(let failure), .failed(let failure): failure.description
            default: String(describing: error)
            }
        return control.withLock { state in
            state.state = .failed(description)
            state.status = status
            return detachActive ? detachActiveRenderer(&state) : nil
        }
    }

    private func qualifyAndActivate(
        _ prepared: PreparedCombinedAggregate, validateBeforeActivation: () throws -> Void
    ) throws {
        func qualify(callbacks: UInt64) throws {
            let frameCount = Int(prepared.output.bufferFrameSize)
            let validCallbackStreak = prepared.runtime.waitForQualifiedStartup(
                minimumConsecutiveCallbacks: callbacks,
                timeout: Self.startupQualificationTimeout(
                    frameCount: frameCount, sampleRate: prepared.output.nominalSampleRate,
                    minimumConsecutiveCallbacks: callbacks))
            try Task.checkCancellation()
            guard validCallbackStreak >= callbacks else {
                throw AggregateStartupQualificationError(expectedFrameCount: frameCount)
            }
        }
        try qualify(callbacks: Self.startupQualificationCallbacks)
        prepared.runtime.beginStartupProbation()
        try qualify(callbacks: Self.probationCallbackCount(for: prepared.output))
        try validateBeforeActivation()
        try Task.checkCancellation()
        prepared.runtime.setOutputMuted(false)
    }

    static func probationCallbackCount(for output: AudioOutputDevice) -> UInt64 {
        guard output.requiresHeadsetClockQualification else { return startupProbationCallbacks }
        let frames = output.nominalSampleRate * headsetAggregateValidationDuration
        return max(startupProbationCallbacks, UInt64(ceil(frames / Double(output.bufferFrameSize))))
    }

    private func prepareCombinedRoute(output: AudioOutputDevice) throws -> CombinedRoutePreparation {
        let freshOutput = try CoreAudioDeviceQuery.outputDevice(id: output.id)
        _ = try Self.supportedRuntimeChannelCount(for: freshOutput)
        try Self.validatePlaybackCallbackCapacity(for: freshOutput)
        return try resolveChannelLayout(for: freshOutput)
    }

    private func resolveChannelLayout(for freshOutput: AudioOutputDevice) throws -> CombinedRoutePreparation {
        let preferredChannels = try? CoreAudioDeviceQuery.preferredStereoChannels(
            objectID: freshOutput.id
        )
        let channelPair = Self.playbackStereoPair(
            preferredChannels: preferredChannels,
            outputChannelCount: freshOutput.outputChannelCount
        )
        let outputStreamChannelCounts = try CoreAudioDeviceQuery.streamChannelCounts(
            objectID: freshOutput.id,
            scope: kAudioDevicePropertyScopeOutput
        )
        guard
            let outputStreamIndex = Self.tapOutputStreamIndex(
                streamChannelCounts: outputStreamChannelCounts,
                playbackChannels: channelPair
            )
        else {
            throw AudioEngineInternalError(
                message: "The selected stereo channels must belong to one mono or stereo output stream."
            )
        }
        return CombinedRoutePreparation(
            output: freshOutput,
            outputStreamIndex: outputStreamIndex,
            outputStreamChannelCounts: outputStreamChannelCounts,
            channelPair: channelPair
        )
    }

    private func prepareCombinedAggregate(
        taps: CombinedTapSet, route: CombinedRoutePreparation, profile: EQProfile,
        targetFrameSize: UInt32, physicalFirst: Bool
    ) throws -> PreparedCombinedAggregate {
        let counts = try validatedTapChannelCounts(taps: taps, route: route)
        let tapChannels = counts.main + counts.systemSounds
        let ordering = physicalFirst ? "physical-first" : "combined"
        let initialTaps = physicalFirst ? nil : try taps.readUIDs()
        let device = try createAggregateDevice(output: route.output, tapUIDs: initialTaps)
        var resources = DetachedCombinedAggregate(deviceID: device)
        do {
            try waitUntilAggregateIsAlive(device)
            var aggregate: AudioOutputDevice
            let mainTapIndex: Int
            if let initialTaps {
                let order = try verifyAggregateComposition(
                    device, output: route.output,
                    expectedTapDriftCompensation: [initialTaps.main: true, initialTaps.systemSounds: true])
                // Composition verification establishes exact membership, but HAL may reorder the taps.
                mainTapIndex = order.first == initialTaps.main ? 0 : 1
                aggregate = try tuneAggregateBufferFrameSize(deviceID: device, targetFrameSize: targetFrameSize)
            } else {
                mainTapIndex = 0
                aggregate = try CoreAudioDeviceQuery.outputDevice(id: device)
            }
            try Self.validatePlaybackCallbackCapacity(for: aggregate)
            let physicalChannels = try CoreAudioDeviceQuery.getChannelCount(
                objectID: route.output.id, scope: kAudioDevicePropertyScopeInput)
            let aggregateChannels =
                physicalFirst
                ? physicalChannels + tapChannels
                : try CoreAudioDeviceQuery.getChannelCount(objectID: device, scope: kAudioDevicePropertyScopeInput)
            guard
                let offsets = Self.tapInputChannelOffsets(
                    physicalInputChannelCount: physicalChannels, aggregateInputChannelCount: aggregateChannels,
                    mainTapChannelCount: counts.main, systemSoundTapChannelCount: counts.systemSounds,
                    mainTapIndex: mainTapIndex, systemSoundTapIndex: 1 - mainTapIndex
                )
            else {
                throw AudioEngineInternalError(
                    message: physicalFirst
                        ? "The anticipated physical-first aggregate input layout is invalid."
                        : "The aggregate input layout does not match its physical output and process taps.")
            }
            let configuration = try Self.prepareDSP(
                profile, sampleRate: aggregate.nominalSampleRate, channelCount: counts.main)
            let runtime = AudioRuntime(
                renderConfiguration: configuration, inputChannelOffset: offsets.main,
                systemSoundInputChannelOffset: offsets.systemSounds,
                expectedCallbackFrames: Int(aggregate.bufferFrameSize),
                maxCallbackFrames: Self.maximumSupportedCallbackFrames)
            resources.runtime = runtime
            runtime.setPlaybackChannelPair(left: route.channelPair.left, right: route.channelPair.right)
            guard let proc = try createCombinedIOProc(deviceID: device, runtime: runtime) else {
                throw CoreAudioError(
                    operation: "AudioDeviceCreateIOProcIDWithBlock(\(ordering) aggregate) returned nil",
                    status: kAudioHardwareUnspecifiedError)
            }
            resources.ioProcID = proc
            let tapInputChannelOffset = min(offsets.main, offsets.systemSounds)
            if physicalFirst {
                try disableAllInputStreams(deviceID: device, ioProcID: proc)
                try startAggregateIO(device: device, proc: proc, ordering: ordering)
                // Keep the physical clock running with inputs disabled while HAL attaches and publishes the taps.
                let uids = try taps.readUIDs()
                try attachTapsToRunningAggregate(taps: taps, aggregateDeviceID: device)
                try waitUntilAggregateHasSubtaps(device, expectedTapIDs: [taps.main, taps.systemSounds])
                try verifyPhysicalFirstAggregateComposition(
                    device, output: route.output, expectedTapUIDOrder: [uids.main, uids.systemSounds])
                let usage = try Self.waitForPhysicalFirstAggregateTapLayout(
                    tapChannelOffset: tapInputChannelOffset,
                    tapChannelCount: tapChannels,
                    readStreamChannelCounts: {
                        try CoreAudioDeviceQuery.streamChannelCounts(
                            objectID: device,
                            scope: kAudioDevicePropertyScopeInput
                        )
                    }
                )
                try applyInputStreamUsage(
                    usage, deviceID: device, ioProcID: proc,
                    failure: "Core Audio did not disable the aggregate's physical input streams.")
                aggregate = try tuneAggregateBufferFrameSize(deviceID: device, targetFrameSize: targetFrameSize)
                try Self.validatePlaybackCallbackCapacity(for: aggregate)
                runtime.updateExpectedCallbackFrames(appliedFrameCount: aggregate.bufferFrameSize)
            } else {
                try configureInputStreamUsage(
                    deviceID: device, ioProcID: proc,
                    tapInputChannelOffset: tapInputChannelOffset, tapChannelCount: tapChannels)
            }

            var output = route.output
            output.bufferFrameSize = aggregate.bufferFrameSize
            return PreparedCombinedAggregate(
                taps: taps, deviceID: device, ioProcID: proc, runtime: runtime,
                output: output, profile: profile)
        } catch {
            disposeDetachedCombinedAggregate(resources, fadeOut: false)
            throw error
        }
    }

    private func startAggregateIO(device: AudioObjectID, proc: AudioDeviceIOProcID, ordering: String) throws {
        try checkOSStatus(AudioDeviceStart(device, proc), operation: "AudioDeviceStart(\(ordering) aggregate)")
    }

    public func update(profile: EQProfile) throws {
        try topologyOperation.withLock { _ in
            if updateDSP(profile: profile) != nil {
                return
            }
            let output = try Self.profileUpdateOutput(
                control.withLock { $0.active?.output }
            )
            try startProtectedAggregate(output: output, profile: profile)
        }
    }

    @discardableResult
    public func updateDSP(
        profile: EQProfile
    ) -> DSPTransitionProgress.Target? {
        publishDSP(profile, for: .activate)
    }

    @discardableResult
    public func beginProgrammeComparison(profile: EQProfile) -> Bool {
        !profile.isBypassed && publishDSP(profile, for: .compare) != nil
    }

    @discardableResult
    public func endProgrammeComparison(restoring profile: EQProfile) -> DSPTransitionProgress.Target? {
        publishDSP(profile, for: .restore)
    }

    private func publishDSP(_ profile: EQProfile, for purpose: DSPPublication) -> DSPTransitionProgress.Target? {
        guard let (runtime, activeProfile) = control.withLock({ $0.active.map { ($0.runtime, $0.profile) } }),
            let config = try? Self.prepareDSP(
                profile, sampleRate: runtime.sampleRate, channelCount: runtime.channelCount)
        else { return nil }

        var processor: EQProcessor? = EQProcessor(renderConfiguration: config)
        return control.withLock { state in
            guard state.active?.runtime === runtime, state.active?.profile == activeProfile else { return nil }
            let target = runtime.publishPendingDSPConfig(processor.take()!, for: purpose)
            if purpose != .compare { state.active?.profile = profile }
            return target
        }
    }

    public func setProgrammeComparisonSelection(
        _ selection: EQProgrammeComparisonSelection
    ) {
        control.withLock { state in
            state.active?.runtime.setProgrammeComparisonSelection(selection)
        }
    }

    public func snapshotProgrammeComparison() -> EQProgrammeComparisonSnapshot {
        return control.withLock { $0.active?.runtime }?.snapshotProgrammeComparison()
            ?? EQProgrammeComparisonSnapshot()
    }

    public func dspTransitionProgress() -> DSPTransitionProgress {
        return control.withLock { $0.active?.runtime }?.dspTransitionProgress() ?? DSPTransitionProgress()
    }

    public func setPreferredAggregateBufferFrameSize(_ frameSize: UInt32) {
        guard frameSize > 0 else {
            return
        }
        control.withLock { state in
            state.preferredAggregateBufferFrameSize = frameSize
        }
    }

    public func muteOutputForTransition() {
        control.withLock { $0.active?.runtime.setOutputMuted(true) }
    }

    public func resumeOutputAfterCancelledTransition() {
        control.withLock { $0.active?.runtime.setOutputMuted(false) }
    }

    public func stop() {
        topologyOperation.withLock { _ in
            stopCombinedResourcesSerialized(restoringDirectPlayback: true)
            let mute = control.withLock { state in
                defer { state.processingMute = nil }
                return state.processingMute
            }
            if let mute { cleanupLedger.dispose(mute) }
            retryCoreAudioCleanup()
        }
    }

    public func snapshotMetrics() -> AudioEngineMetrics {
        control.withLock { $0.active?.runtime }?.snapshotMetrics() ?? AudioEngineMetrics()
    }

    public func snapshotLatencyMetadata() -> AudioEngineLatencyMetadata? {
        guard let route = control.withLock({ $0.active.map { ($0.output.id, $0.deviceID) } }) else { return nil }
        return AudioEngineLatencyMetadata(
            physicalDevice: Self.latencyMetadata(deviceID: route.0),
            aggregateDevice: Self.latencyMetadata(deviceID: route.1)
        )
    }

    public func resetDiagnostics() {
        control.withLock { $0.active?.runtime }?.resetMetrics()
    }

    #if DEBUG
        public func simulateRenderStallForTesting() {
            control.withLock { $0.active?.runtime }?.simulateRenderStallForTesting()
        }
    #endif

    private func stopCombinedResourcesSerialized(
        restoringDirectPlayback: Bool = false
    ) {
        let previous = control.withLock { state in
            state.state = .stopped
            state.status = .stopped
            return detachActiveRenderer(&state)
        }
        // Explicit handback releases capture immediately. Route rebuilds fade first.
        if let previous {
            disposeDetachedCombinedAggregate(previous.renderer, fadeOut: !restoringDirectPlayback)
            destroyTapSet(previous.taps)
        }
    }

    private func detachActiveRenderer(
        _ state: inout ControlState
    ) -> (renderer: DetachedCombinedAggregate, taps: CombinedTapSet)? {
        guard let active = state.active else { return nil }
        state.active = nil
        return (active.resources, active.taps)
    }

    private func disposeDetachedCombinedAggregate(
        _ detached: DetachedCombinedAggregate,
        fadeOut: Bool = true
    ) {
        if fadeOut {
            detached.runtime?.fadeOutForStop()
        }
        detached.runtime?.markStopping()
        let runtime = detached.runtime
        var resources = CoreAudioResourceCleanupLedger.PendingResources(
            operation: "dispose combined aggregate",
            completion: { runtime?.drainDSPConfigBoxes() }
        )
        if detached.deviceID != kAudioObjectUnknown,
            let ioProcID = detached.ioProcID
        {
            resources.ioProcs.append(.init(deviceID: detached.deviceID, ioProcID: ioProcID))
        }
        if detached.deviceID != kAudioObjectUnknown {
            resources.aggregateDeviceIDs.append(detached.deviceID)
        }
        _ = cleanupLedger.dispose(resources)
    }

    private func destroyTapSet(_ taps: CombinedTapSet) {
        _ = cleanupLedger.dispose(
            .init(operation: "destroy combined process taps", tapIDs: [taps.main, taps.systemSounds]))
    }

    private func requireCompletedCoreAudioCleanup(operation: String) throws {
        for attempt in 0..<3 {
            if cleanupLedger.retryPending() {
                return
            }
            if attempt < 2 {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        throw CoreAudioError(
            operation: "Complete prior Core Audio cleanup before \(operation)",
            status: kAudioHardwareUnspecifiedError
        )
    }

    private func retryCoreAudioCleanup() {
        _ = try? requireCompletedCoreAudioCleanup(operation: "finish stopping audio")
    }

    private func createSystemTaps(
        output: AudioOutputDevice,
        streamIndex: Int
    ) throws -> CombinedTapSet {
        func createTap(_ description: CATapDescription, label: String) throws -> AudioObjectID {
            var tapID = AudioObjectID(kAudioObjectUnknown)
            try checkOSStatus(
                AudioHardwareCreateProcessTap(description, &tapID),
                operation: "AudioHardwareCreateProcessTap(\(label))")
            return tapID
        }
        let ownProcess = try currentAudioProcessObjectID()
        let mainTapID = try createTap(
            Self.makeSystemTapDescription(excluding: [ownProcess], outputUID: output.uid, streamIndex: streamIndex),
            label: "main")
        do {
            let systemSoundTapID = try createTap(
                Self.makeSystemSoundTapDescription(outputUID: output.uid, streamIndex: streamIndex),
                label: "system sounds")
            return CombinedTapSet(
                main: mainTapID, systemSounds: systemSoundTapID, outputUID: output.uid,
                outputStreamIndex: streamIndex, outputNominalSampleRate: Int64(output.nominalSampleRate.rounded()))
        } catch {
            cleanupLedger.dispose(.init(operation: "destroy combined process taps", tapIDs: [mainTapID]))
            throw error
        }
    }

    private static func configuredTapDescription(_ description: CATapDescription, name: String) -> CATapDescription {
        description.name = name
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        description.isMixdown = false
        description.bundleIDs = [Self.systemSoundServerBundleID]
        description.isProcessRestoreEnabled = true
        return description
    }

    static func makeSystemTapDescription(
        excluding processes: [AudioObjectID],
        outputUID: String,
        streamIndex: Int
    ) -> CATapDescription {
        configuredTapDescription(
            CATapDescription(excludingProcesses: processes, deviceUID: outputUID, stream: UInt(streamIndex)),
            name: "GlassEQ System Output Tap"
        )
    }

    static func makeSystemSoundTapDescription(
        outputUID: String,
        streamIndex: Int
    ) -> CATapDescription {
        configuredTapDescription(
            CATapDescription(processes: [], deviceUID: outputUID, stream: UInt(streamIndex)),
            name: "GlassEQ System Sounds Tap"
        )
    }

    private func createAggregateDevice(
        output: AudioOutputDevice, tapUIDs: (main: String, systemSounds: String)?
    ) throws -> AudioObjectID {
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "GlassEQ Private Output Device",
            kAudioAggregateDeviceUIDKey: "com.glasseq.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: output.uid,
                    kAudioSubDeviceInputChannelsKey: 0,
                    kAudioSubDeviceOutputChannelsKey: output.outputChannelCount,
                    kAudioSubDeviceDriftCompensationKey: false,
                ]
            ],
        ]
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        let ordering = tapUIDs == nil ? "physical-first" : "combined"
        let operation = "AudioHardwareCreateAggregateDevice(\(ordering))"
        if let tapUIDs {
            description[kAudioAggregateDeviceTapListKey] = [tapUIDs.main, tapUIDs.systemSounds].map {
                uid -> [String: Any] in
                [
                    kAudioSubTapUIDKey: uid, kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationHighQuality,
                ]
            }
        }
        try checkOSStatus(
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID), operation: operation)
        return deviceID
    }

    private func attachTapsToRunningAggregate(
        taps: CombinedTapSet,
        aggregateDeviceID: AudioObjectID
    ) throws {
        do {
            try AudioHardwareAggregateDevice(id: aggregateDeviceID).setSubtaps([
                AudioHardwareTap(id: taps.main),
                AudioHardwareTap(id: taps.systemSounds),
            ])
        } catch let error as AudioHardwareError {
            throw CoreAudioError(operation: "AudioHardwareAggregateDevice.setSubtaps", status: error.error)
        }
    }

    private func validatedTapChannelCounts(
        taps: CombinedTapSet,
        route: CombinedRoutePreparation
    ) throws -> (main: Int, systemSounds: Int) {
        let mainFormat = try processTapFormat(taps.main)
        let systemSoundFormat = try processTapFormat(taps.systemSounds)
        let expectedChannelCount = route.outputStreamChannelCounts[route.outputStreamIndex]
        guard mainFormat.channelCount == expectedChannelCount,
            systemSoundFormat.channelCount == mainFormat.channelCount
        else {
            throw AudioEngineInternalError(
                message: "The process-tap formats do not match the selected output stream."
            )
        }
        guard
            Self.tapSampleRateMatchesOutput(
                tapSampleRate: mainFormat.sampleRate,
                outputSampleRate: route.output.nominalSampleRate
            ),
            Self.tapSampleRateMatchesOutput(
                tapSampleRate: systemSoundFormat.sampleRate,
                outputSampleRate: route.output.nominalSampleRate
            )
        else {
            throw ProcessTapFormatNotSettledError(
                expectedSampleRate: route.output.nominalSampleRate,
                mainSampleRate: mainFormat.sampleRate,
                systemSoundSampleRate: systemSoundFormat.sampleRate
            )
        }
        return (mainFormat.channelCount, systemSoundFormat.channelCount)
    }

    private func processTapFormat(_ tapID: AudioObjectID) throws -> ProcessTapFormat {
        let format = try CoreAudioDeviceQuery.readProperty(
            objectID: tapID, selector: kAudioTapPropertyFormat,
            initialValue: AudioStreamBasicDescription(), name: "tap format")
        guard format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            format.mBitsPerChannel == 32
        else {
            throw AudioEngineInternalError(
                message: "Core Audio returned an unsupported process-tap sample format."
            )
        }
        return ProcessTapFormat(sampleRate: format.mSampleRate, channelCount: Int(format.mChannelsPerFrame))
    }

    private func waitUntilAggregateIsAlive(_ deviceID: AudioObjectID) throws {
        _ = try Self.pollUntil(
            timeout: .seconds(3), pollInterval: 0.1,
            timeoutError: {
                CoreAudioError(
                    operation: "combined aggregate did not become alive", status: kAudioHardwareNotRunningError)
            }
        ) {
            try CoreAudioDeviceQuery.isDeviceAlive(id: deviceID) ? () : nil
        }
    }

    private func waitUntilAggregateHasSubtaps(_ deviceID: AudioObjectID, expectedTapIDs: [AudioObjectID]) throws {
        let aggregate = AudioHardwareAggregateDevice(id: deviceID)
        _ = try Self.pollUntil(
            timeout: .seconds(3), pollInterval: 0.001,
            timeoutError: {
                CoreAudioError(
                    operation: "combined aggregate did not publish its process taps",
                    status: kAudioHardwareNotRunningError)
            }
        ) {
            do {
                return try aggregate.subtaps.map(\.id) == expectedTapIDs ? () : nil
            } catch let error as AudioHardwareError {
                throw CoreAudioError(operation: "AudioHardwareAggregateDevice.subtaps", status: error.error)
            }
        }
    }

    private static func pollUntil<Value>(
        timeout: Duration,
        pollInterval: TimeInterval,
        now: () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        timeoutError: () -> any Error,
        attempt: () throws -> Value?
    ) throws -> Value {
        let deadline = now().advanced(by: timeout)
        var lastError: (any Error)?
        while true {
            try Task.checkCancellation()
            do {
                let value = try attempt()
                lastError = nil
                if let value { return value }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
            guard now() < deadline else { break }
            sleep(pollInterval)
        }
        try Task.checkCancellation()
        throw lastError ?? timeoutError()
    }

    static func waitForPhysicalFirstAggregateTapLayout(
        tapChannelOffset: Int,
        tapChannelCount: Int,
        timeout: Duration = .seconds(3),
        pollInterval: TimeInterval = 0.001,
        now: () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        readStreamChannelCounts: () throws -> [Int]
    ) throws -> [UInt32] {
        try pollUntil(
            timeout: timeout, pollInterval: pollInterval, now: now, sleep: sleep,
            timeoutError: {
                AudioEngineInternalError(
                    message: "The live aggregate tap layout does not match the prepared audio runtime.")
            }
        ) {
            inputStreamUsage(
                streamChannelCounts: try readStreamChannelCounts(),
                tapChannelOffset: tapChannelOffset,
                tapChannelCount: tapChannelCount
            )
        }
    }

    private func tuneAggregateBufferFrameSize(
        deviceID: AudioObjectID,
        targetFrameSize: UInt32
    ) throws -> AudioOutputDevice {
        var aggregate = try CoreAudioDeviceQuery.outputDevice(id: deviceID)
        let range = try CoreAudioDeviceQuery.bufferFrameSizeRangeValue(objectID: deviceID)
        let requested = min(max(targetFrameSize, range.minimum), range.maximum)
        guard aggregate.bufferFrameSize != requested else { return aggregate }
        do {
            try CoreAudioDeviceQuery.setBufferFrameSize(requested, objectID: deviceID)
            for attempt in 0..<3 {
                aggregate = try CoreAudioDeviceQuery.outputDevice(id: deviceID)
                if aggregate.bufferFrameSize == requested { return aggregate }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.01) }
            }
        } catch {
            return aggregate
        }
        return aggregate
    }

    private func verifyAggregateComposition(
        _ deviceID: AudioObjectID,
        output: AudioOutputDevice,
        expectedTapDriftCompensation: [String: Bool]
    ) throws -> [String] {
        let composition = try checkedComposition(deviceID: deviceID, output: output)
        guard
            let tapEntries = composition[kAudioAggregateDeviceTapListKey]
                as? [NSDictionary],
            let tapUIDOrder = Self.validatedAggregateTapUIDOrder(
                tapEntries,
                expectedTapDriftCompensation: expectedTapDriftCompensation
            )
        else {
            throw AudioEngineInternalError(
                message: "Core Audio returned an invalid process-tap composition."
            )
        }
        return tapUIDOrder
    }

    private func verifyPhysicalFirstAggregateComposition(
        _ deviceID: AudioObjectID,
        output: AudioOutputDevice,
        expectedTapUIDOrder: [String]
    ) throws {
        let composition = try checkedComposition(deviceID: deviceID, output: output)
        guard
            let tapEntries = composition[kAudioAggregateDeviceTapListKey]
                as? [NSDictionary]
        else {
            throw AudioEngineInternalError(
                message: "Core Audio did not publish the live process-tap composition."
            )
        }
        let tapUIDOrder = tapEntries.compactMap {
            $0[kAudioSubTapUIDKey] as? String
        }
        guard tapEntries.count == expectedTapUIDOrder.count, tapUIDOrder == expectedTapUIDOrder else {
            throw AudioEngineInternalError(
                message: "Core Audio changed the live process-tap membership or order."
            )
        }
    }

    private func checkedComposition(deviceID: AudioObjectID, output: AudioOutputDevice) throws -> [String: Any] {
        let mainUID = try CoreAudioDeviceQuery.getStringProperty(
            objectID: deviceID, selector: kAudioAggregateDevicePropertyMainSubDevice)
        guard mainUID == output.uid else {
            throw AudioEngineInternalError(
                message: "The aggregate clock source does not match the selected output."
            )
        }

        do {
            return try AudioHardwareAggregateDevice(id: deviceID).composition
        } catch let error as AudioHardwareError {
            throw CoreAudioError(operation: "AudioObjectGetPropertyData(aggregate composition)", status: error.error)
        }
    }

    static func validatedAggregateTapUIDOrder(
        _ tapEntries: [NSDictionary],
        expectedTapDriftCompensation: [String: Bool]
    ) -> [String]? {
        guard tapEntries.count == expectedTapDriftCompensation.count else {
            return nil
        }
        var tapUIDOrder: [String] = []
        tapUIDOrder.reserveCapacity(tapEntries.count)
        for entry in tapEntries {
            guard let uid = entry[kAudioSubTapUIDKey] as? String,
                let drift = entry[kAudioSubTapDriftCompensationKey] as? NSNumber,
                let expectedDrift = expectedTapDriftCompensation[uid],
                drift.boolValue == expectedDrift
            else {
                return nil
            }
            if expectedDrift {
                guard
                    let quality = entry[kAudioSubTapDriftCompensationQualityKey]
                        as? NSNumber,
                    quality.uint32Value == kAudioAggregateDriftCompensationHighQuality
                else {
                    return nil
                }
            }
            tapUIDOrder.append(uid)
        }
        guard Set(tapUIDOrder) == Set(expectedTapDriftCompensation.keys) else {
            return nil
        }
        return tapUIDOrder
    }

    private func createCombinedIOProc(
        deviceID: AudioObjectID,
        runtime: AudioRuntime
    ) throws -> AudioDeviceIOProcID? {
        var ioProcID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, deviceID, nil) {
            _, inputData, inputTime, outputData, outputTime in
            runtime.render(
                inputData: inputData,
                inputTime: inputTime.pointee,
                outputData: outputData,
                outputTime: outputTime.pointee
            )
        }
        try checkOSStatus(status, operation: "AudioDeviceCreateIOProcIDWithBlock(combined aggregate)")
        return ioProcID
    }

    private func configureInputStreamUsage(
        deviceID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID,
        tapInputChannelOffset: Int,
        tapChannelCount: Int
    ) throws {
        let streamChannelCounts = try CoreAudioDeviceQuery.streamChannelCounts(
            objectID: deviceID,
            scope: kAudioDevicePropertyScopeInput
        )
        guard
            let usage = Self.inputStreamUsage(
                streamChannelCounts: streamChannelCounts,
                tapChannelOffset: tapInputChannelOffset,
                tapChannelCount: tapChannelCount
            )
        else {
            throw AudioEngineInternalError(
                message: "The aggregate input streams cannot isolate the process tap from physical input."
            )
        }
        try applyInputStreamUsage(
            usage, deviceID: deviceID, ioProcID: ioProcID,
            failure: "Core Audio did not disable the aggregate's physical input streams.")
    }

    private func disableAllInputStreams(
        deviceID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID
    ) throws {
        let streamCount = try CoreAudioDeviceQuery.streamChannelCounts(
            objectID: deviceID,
            scope: kAudioDevicePropertyScopeInput
        ).count
        guard streamCount > 0 else {
            return
        }
        let usage = Array(repeating: UInt32(0), count: streamCount)
        try applyInputStreamUsage(
            usage, deviceID: deviceID, ioProcID: ioProcID,
            failure: "Core Audio did not disable the physical-first aggregate's input streams.")
    }

    private func applyInputStreamUsage(
        _ usage: [UInt32], deviceID: AudioObjectID, ioProcID: AudioDeviceIOProcID, failure: String
    ) throws {
        try Self.setIOProcStreamUsage(usage, deviceID: deviceID, ioProcID: ioProcID)
        let actual = try Self.ioProcStreamUsage(streamCount: usage.count, deviceID: deviceID, ioProcID: ioProcID)
        guard actual == usage else { throw AudioEngineInternalError(message: failure) }
    }

    private static func setIOProcStreamUsage(
        _ usage: [UInt32],
        deviceID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID
    ) throws {
        var address = PropertyAddress(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioDevicePropertyScopeInput)
        try withIOProcStreamUsageStorage(streamCount: usage.count, usage: usage, ioProcID: ioProcID) { storage, size in
            try checkOSStatus(
                AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, storage),
                operation: "AudioObjectSetPropertyData(input IOProc stream usage)"
            )
        }
    }

    private static func ioProcStreamUsage(
        streamCount: Int,
        deviceID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID
    ) throws -> [UInt32] {
        var address = PropertyAddress(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioDevicePropertyScopeInput)
        return try withIOProcStreamUsageStorage(streamCount: streamCount, ioProcID: ioProcID) { storage, expectedSize in
            var size = expectedSize
            try checkOSStatus(
                AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, storage),
                operation: "AudioObjectGetPropertyData(input IOProc stream usage)"
            )
            guard size == expectedSize else {
                throw AudioEngineInternalError(message: "Core Audio returned invalid input stream-usage metadata.")
            }
            let header = storage.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            guard Int(header.pointee.mNumberStreams) == streamCount else {
                throw AudioEngineInternalError(
                    message: "Core Audio returned the wrong number of input stream-usage entries."
                )
            }
            let values = storage.advanced(by: Self.ioProcStreamUsageValuesOffset).assumingMemoryBound(to: UInt32.self)
            return (0..<streamCount).map { values[$0] }
        }
    }

    private static func withIOProcStreamUsageStorage<Result>(
        streamCount: Int,
        usage: [UInt32]? = nil,
        ioProcID: AudioDeviceIOProcID,
        _ body: (UnsafeMutableRawPointer, UInt32) throws -> Result
    ) rethrows -> Result {
        let byteCount = ioProcStreamUsageValuesOffset + streamCount * MemoryLayout<UInt32>.stride
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { storage.deallocate() }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        let header = storage.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        header.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        header.pointee.mNumberStreams = UInt32(streamCount)
        if let usage {
            let values = storage.advanced(by: ioProcStreamUsageValuesOffset).assumingMemoryBound(to: UInt32.self)
            for (index, enabled) in usage.enumerated() { values[index] = enabled }
        }
        return try body(storage, UInt32(byteCount))
    }

    private static let ioProcStreamUsageValuesOffset =
        MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!

    private func currentAudioProcessObjectID() throws -> AudioObjectID {
        do {
            guard let process = try AudioHardwareSystem.shared.process(for: getpid()), process.id != kAudioObjectUnknown
            else {
                throw AudioEngineInternalError(message: "Core Audio did not publish the GlassEQ process object.")
            }
            return process.id
        } catch let error as AudioHardwareError {
            throw CoreAudioError(operation: "AudioObjectGetPropertyData(translate pid)", status: error.error)
        }
    }

    static func systemSoundPreampGains(
        for configuration: EQConfiguration
    ) -> (left: Float, right: Float) {
        guard !configuration.isBypassed else {
            return (left: 1, right: 1)
        }
        let channels = configuration.channelConfigurations
        let left =
            channels.first?.preampLinearGain
            ?? configuration.preampLinearGain
        let right =
            channels.count > 1
            ? channels[1].preampLinearGain
            : left
        return (left, right)
    }

    package static func status(from error: Error) -> AudioEngineStatus {
        let failure = failure(from: error)
        return failure.category == .systemAudioCapturePermission ? .permissionRequired(failure) : .failed(failure)
    }

    private static func failure(from error: Error) -> AudioEngineFailure {
        if let coreAudioError = error as? CoreAudioError {
            return classifyCoreAudioError(coreAudioError)
        }
        if let availabilityError = error as? AudioDeviceAvailabilityError {
            let category: AudioEngineFailure.Category =
                switch availabilityError {
                case .unsupportedOutputChannelCount, .unsupportedOutputBufferFrameSize: .deviceFormatUnsupported
                default: .outputDeviceUnavailable
                }
            return AudioEngineFailure(
                category: category,
                userMessage: availabilityError.description,
                operation: "CoreAudioDeviceQuery"
            )
        }
        return AudioEngineFailure(
            category: .coreAudioOperationFailed,
            userMessage: String(describing: error),
            operation: "SystemTapAudioEngine"
        )
    }

    static func prepareDSP(_ profile: EQProfile, sampleRate: Double, channelCount: Int) throws -> EQRenderConfiguration
    {
        try EQRenderConfiguration.prepare(
            profile: profile, sampleRate: sampleRate, channelCount: channelCount,
            maximumUsableFrequency: EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate))
    }

    static func supportedRuntimeChannelCount(
        for output: AudioOutputDevice
    ) throws -> Int {
        guard output.outputChannelCount > 0 else {
            throw AudioDeviceAvailabilityError.outputDeviceHasNoOutputChannels(output.id)
        }
        guard output.outputChannelCount <= CoreAudioDeviceQuery.maxChannelCount else {
            throw AudioDeviceAvailabilityError.unsupportedOutputChannelCount(
                output.id,
                output.outputChannelCount
            )
        }
        return output.outputChannelCount
    }

    static func validatePlaybackCallbackCapacity(
        for output: AudioOutputDevice
    ) throws {
        guard output.bufferFrameSize <= UInt32(maximumSupportedCallbackFrames) else {
            throw AudioDeviceAvailabilityError.unsupportedOutputBufferFrameSize(
                output.id,
                output.bufferFrameSize,
                maximum: UInt32(maximumSupportedCallbackFrames)
            )
        }
    }

    static func startupCallbackIsValid(
        mainInputFrameCount: Int,
        systemSoundInputFrameCount: Int,
        outputFrameCount: Int,
        expectedFrameCount: Int,
        timestampsAreStable: Bool
    ) -> Bool {
        expectedFrameCount > 0
            && mainInputFrameCount == expectedFrameCount
            && (systemSoundInputFrameCount == 0
                || systemSoundInputFrameCount == expectedFrameCount)
            && outputFrameCount == expectedFrameCount
            && timestampsAreStable
    }

    static func combinedTapMatchesRoute(
        existingOutputUID: String?,
        existingOutputStreamIndex: Int?,
        existingNominalSampleRate: Int64?,
        output: AudioOutputDevice,
        outputStreamIndex: Int
    ) -> Bool {
        guard output.nominalSampleRate.isFinite,
            output.nominalSampleRate > 0,
            output.nominalSampleRate <= CoreAudioDeviceQuery.maxSampleRate
        else {
            return false
        }
        return existingOutputUID == output.uid
            && existingOutputStreamIndex == outputStreamIndex
            && existingNominalSampleRate == Int64(output.nominalSampleRate.rounded())
    }

    static func tapSampleRateMatchesOutput(
        tapSampleRate: Double,
        outputSampleRate: Double
    ) -> Bool {
        tapSampleRate.isFinite
            && outputSampleRate.isFinite
            && tapSampleRate > 0
            && outputSampleRate > 0
            && abs(tapSampleRate - outputSampleRate) < 1
    }

    static func startupAttemptFrameSizes(requestedFrameSize: UInt32) -> [UInt32] {
        var attempts = [requestedFrameSize, requestedFrameSize]
        if let saferFrameSize = [UInt32(16), 32, 64, 128].first(where: {
            $0 > requestedFrameSize
        }) {
            attempts.append(saferFrameSize)
        }
        return attempts
    }

    static func runCombinedStartupAttempts(
        frameSizes: [UInt32],
        attempt: (UInt32) throws -> Void,
        waitBeforeRetry: () -> Void
    ) throws {
        for (index, frameSize) in frameSizes.enumerated() {
            do {
                try Task.checkCancellation()
                try attempt(frameSize)
                return
            } catch {
                let hasAnotherAttempt = index + 1 < frameSizes.count

                guard Self.isRetryableCombinedStartupError(error),
                    hasAnotherAttempt
                else {
                    throw error
                }
                waitBeforeRetry()
            }
        }

    }

    static func isRetryableCombinedStartupError(_ error: any Error) -> Bool {
        error is AggregateStartupQualificationError
            || error is ProcessTapFormatNotSettledError
    }

    static func startupQualificationTimeout(
        frameCount: Int,
        sampleRate: Double,
        minimumConsecutiveCallbacks: UInt64
    ) -> TimeInterval {
        guard frameCount > 0,
            sampleRate.isFinite,
            sampleRate > 0
        else {
            return 0.25
        }
        let callbacksIncludingSlopeAcquisition = Double(
            minimumConsecutiveCallbacks + 10
        )
        let expectedDuration =
            callbacksIncludingSlopeAcquisition
            * Double(frameCount) / sampleRate
        return min(max(expectedDuration * 2, 0.25), 3)
    }

    static func playbackStereoPair(
        preferredChannels: (left: UInt32, right: UInt32)?,
        outputChannelCount: Int
    ) -> (left: Int, right: Int) {
        guard outputChannelCount > 1 else {
            return outputChannelCount == 1 ? (0, 0) : (0, 1)
        }
        guard let preferredChannels,
            preferredChannels.left >= 1,
            preferredChannels.right >= 1,
            preferredChannels.left != preferredChannels.right,
            preferredChannels.left <= UInt32(outputChannelCount),
            preferredChannels.right <= UInt32(outputChannelCount)
        else {
            return (0, 1)
        }
        return (
            Int(preferredChannels.left) - 1,
            Int(preferredChannels.right) - 1
        )
    }

    static func tapOutputStreamIndex(
        streamChannelCounts: [Int],
        playbackChannels: (left: Int, right: Int)
    ) -> Int? {
        guard !streamChannelCounts.isEmpty,
            streamChannelCounts.allSatisfy({ $0 > 0 }),
            playbackChannels.left >= 0,
            playbackChannels.right >= 0
        else {
            return nil
        }
        var channelOffset = 0
        for (streamIndex, channelCount) in streamChannelCounts.enumerated() {
            let upperBound = channelOffset + channelCount
            if playbackChannels.left >= channelOffset,
                playbackChannels.left < upperBound,
                playbackChannels.right >= channelOffset,
                playbackChannels.right < upperBound
            {
                return channelCount <= 2 ? streamIndex : nil
            }
            channelOffset = upperBound
        }
        return nil
    }

    static func encodedPlaybackChannelPair(left: Int, right: Int) -> UInt64 {
        let maxChannelIndex = CoreAudioDeviceQuery.maxChannelCount - 1
        let clampedLeft = UInt64(min(max(left, 0), maxChannelIndex))
        let clampedRight = UInt64(min(max(right, 0), maxChannelIndex))
        return (clampedLeft << 32) | clampedRight
    }

    static func decodedPlaybackChannelPair(
        _ encoded: UInt64
    ) -> (left: Int, right: Int) {
        (Int(encoded >> 32), Int(encoded & 0xFFFF_FFFF))
    }

    static func tapToOutputLatencyNanoseconds(
        inputTime: AudioTimeStamp,
        outputTime: AudioTimeStamp
    ) -> UInt64? {
        guard inputTime.mFlags.contains(.hostTimeValid),
            outputTime.mFlags.contains(.hostTimeValid),
            outputTime.mHostTime >= inputTime.mHostTime
        else {
            return nil
        }
        return AudioConvertHostTimeToNanos(outputTime.mHostTime - inputTime.mHostTime)
    }

    static func callbackTimingNanoseconds(
        inputTime: AudioTimeStamp,
        callbackHostTime: UInt64,
        outputTime: AudioTimeStamp
    ) -> (inputAge: UInt64, outputLead: UInt64)? {
        guard inputTime.mFlags.contains(.hostTimeValid),
            outputTime.mFlags.contains(.hostTimeValid),
            callbackHostTime >= inputTime.mHostTime,
            outputTime.mHostTime >= callbackHostTime
        else {
            return nil
        }
        return (
            inputAge: AudioConvertHostTimeToNanos(callbackHostTime - inputTime.mHostTime),
            outputLead: AudioConvertHostTimeToNanos(outputTime.mHostTime - callbackHostTime)
        )
    }

    static func tapInputChannelOffsets(
        physicalInputChannelCount: Int,
        aggregateInputChannelCount: Int,
        mainTapChannelCount: Int,
        systemSoundTapChannelCount: Int,
        mainTapIndex: Int = 0,
        systemSoundTapIndex: Int = 1
    ) -> (main: Int, systemSounds: Int)? {
        guard physicalInputChannelCount >= 0,
            mainTapChannelCount > 0,
            systemSoundTapChannelCount == mainTapChannelCount,
            Set([mainTapIndex, systemSoundTapIndex]) == Set([0, 1]),
            aggregateInputChannelCount == physicalInputChannelCount
                + mainTapChannelCount
                + systemSoundTapChannelCount
        else {
            return nil
        }
        return (
            main: physicalInputChannelCount
                + (mainTapIndex == 0 ? 0 : systemSoundTapChannelCount),
            systemSounds: physicalInputChannelCount
                + (systemSoundTapIndex == 0 ? 0 : mainTapChannelCount)
        )
    }

    static func inputStreamUsage(
        streamChannelCounts: [Int],
        tapChannelOffset: Int,
        tapChannelCount: Int
    ) -> [UInt32]? {
        guard tapChannelOffset >= 0,
            tapChannelCount > 0
        else {
            return nil
        }
        let tapRange = tapChannelOffset..<(tapChannelOffset + tapChannelCount)
        var channelOffset = 0
        var enabledChannelCount = 0
        var usage: [UInt32] = []
        usage.reserveCapacity(streamChannelCounts.count)

        for channelCount in streamChannelCounts {
            guard channelCount > 0 else {
                return nil
            }
            let streamRange = channelOffset..<(channelOffset + channelCount)
            if streamRange.clamped(to: tapRange).isEmpty {
                usage.append(0)
            } else if tapRange.contains(streamRange.lowerBound),
                tapRange.contains(streamRange.upperBound - 1)
            {
                usage.append(1)
                enabledChannelCount += channelCount
            } else {
                return nil
            }
            channelOffset = streamRange.upperBound
        }

        guard enabledChannelCount == tapChannelCount,
            channelOffset == tapRange.upperBound
        else {
            return nil
        }
        return usage
    }

    static func copyInputSamples(
        from buffers: UnsafeMutableAudioBufferListPointer,
        into samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int,
        sourceChannelOffset: Int
    ) {
        guard frameCount > 0,
            channelCount > 0,
            sourceChannelOffset >= 0,
            frameCount * channelCount <= samples.count
        else {
            return
        }
        if sourceChannelOffset == 0,
            buffers.count == 1,
            let data = buffers[0].mData?.assumingMemoryBound(to: Float.self),
            Int(buffers[0].mNumberChannels) == channelCount
        {
            let sampleCount = frameCount * channelCount
            if sampleCount <= Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.stride,
                let destination = samples.baseAddress
            {
                destination.update(from: data, count: sampleCount)
                return
            }
        }

        for channel in 0..<channelCount {
            let source = inputChannel(in: buffers, channel: sourceChannelOffset + channel)
            let available = min(frameCount, source?.frameCount ?? 0)
            if let source {
                for frame in 0..<available {
                    samples[frame * channelCount + channel] = source.data[frame * source.stride]
                }
            }
            for frame in available..<frameCount {
                samples[frame * channelCount + channel] = 0
            }
        }
    }

    @discardableResult
    static func mixInputSamples(
        from buffers: UnsafeMutableAudioBufferListPointer,
        into samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int,
        sourceChannelOffset: Int,
        preampGains: (left: Float, right: Float),
        incomingPreampGains: (left: Float, right: Float)? = nil,
        transition: borrowing EQTransitionRenderResult = EQTransitionRenderResult()
    ) -> UInt64 {
        guard frameCount > 0,
            channelCount > 0,
            sourceChannelOffset >= 0,
            frameCount * channelCount <= samples.count
        else {
            return 0
        }

        var saturatedSamples: UInt64 = 0
        let targetPreampGains = incomingPreampGains ?? preampGains
        for channel in 0..<channelCount {
            guard let source = inputChannel(in: buffers, channel: sourceChannelOffset + channel) else {
                continue
            }
            let gain = channel == 1 ? preampGains.right : preampGains.left
            let targetGain = channel == 1 ? targetPreampGains.right : targetPreampGains.left
            for frame in 0..<min(frameCount, source.frameCount) {
                let effectiveGain: Float
                if gain != targetGain {
                    let weight = transition.incomingBlendWeight(frameOffset: frame)
                    effectiveGain = (1 - weight) * gain + weight * targetGain
                } else {
                    effectiveGain = gain
                }
                let additionalSample = source.data[frame * source.stride] * effectiveGain
                guard additionalSample != 0 else {
                    continue
                }
                let index = frame * channelCount + channel
                let output = EQProcessor.saturate(samples[index] + additionalSample)
                samples[index] = output.sample
                if output.saturated {
                    saturatedSamples += 1
                }
            }
        }
        return saturatedSamples
    }

    private static func inputChannel(
        in buffers: UnsafeMutableAudioBufferListPointer,
        channel: Int
    ) -> (data: UnsafePointer<Float>, stride: Int, frameCount: Int)? {
        var offset = channel
        for buffer in buffers {
            let channels = Int(buffer.mNumberChannels)
            guard offset < channels else {
                offset -= channels
                continue
            }
            let samples = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self), offset < samples else {
                return nil
            }
            return (UnsafePointer(data + offset), channels, 1 + (samples - 1 - offset) / channels)
        }
        return nil
    }

    static func monoDownmix(
        _ samples: UnsafeBufferPointer<Float>,
        frame: Int,
        sourceChannelCount: Int
    ) -> Float {
        guard frame >= 0 else {
            return 0
        }
        let sourceChannelCount = max(sourceChannelCount, 1)
        let sampleBaseResult = frame.multipliedReportingOverflow(
            by: sourceChannelCount
        )
        guard !sampleBaseResult.overflow else {
            return 0
        }
        let sampleBase = sampleBaseResult.partialValue
        guard sampleBase >= 0, sampleBase < samples.count else {
            return 0
        }
        guard sourceChannelCount > 1,
            sampleBase + 1 < samples.count
        else {
            return samples[sampleBase]
        }
        return (samples[sampleBase] + samples[sampleBase + 1]) * 0.5
    }

    static func copyInterleavedSamples(
        _ samples: UnsafeBufferPointer<Float>,
        sourceFrameOffset: Int,
        destinationFrameOffset: Int,
        frameCount: Int,
        sourceChannelCount: Int,
        destinationLeftChannel: Int = 0,
        destinationRightChannel: Int = 1,
        to buffers: UnsafeMutableAudioBufferListPointer
    ) {
        let sourceChannelCount = max(sourceChannelCount, 1)
        if buffers.count == 1,
            let data = buffers[0].mData?.assumingMemoryBound(to: Float.self),
            Int(buffers[0].mNumberChannels) == 1,
            sourceChannelCount > 1,
            frameCount > 0,
            sourceFrameOffset >= 0,
            destinationFrameOffset >= 0
        {
            let destinationSamples =
                Int(buffers[0].mDataByteSize)
                / MemoryLayout<Float>.stride
            for frameIndex in 0..<frameCount
            where destinationFrameOffset + frameIndex < destinationSamples {
                data[destinationFrameOffset + frameIndex] = monoDownmix(
                    samples,
                    frame: sourceFrameOffset + frameIndex,
                    sourceChannelCount: sourceChannelCount
                )
            }
            return
        }

        if buffers.count == 1,
            let data = buffers[0].mData?.assumingMemoryBound(to: Float.self),
            Int(buffers[0].mNumberChannels) == sourceChannelCount,
            destinationLeftChannel == 0,
            destinationRightChannel == 1,
            frameCount > 0,
            sourceFrameOffset >= 0,
            destinationFrameOffset >= 0
        {
            let copySamples = frameCount * sourceChannelCount
            let sourceSampleStart = sourceFrameOffset * sourceChannelCount
            let destinationSampleStart = destinationFrameOffset * sourceChannelCount
            let destinationSamples =
                Int(buffers[0].mDataByteSize)
                / MemoryLayout<Float>.stride
            if sourceSampleStart + copySamples <= samples.count,
                destinationSampleStart + copySamples <= destinationSamples,
                let source = samples.baseAddress
            {
                data.advanced(by: destinationSampleStart).update(
                    from: source.advanced(by: sourceSampleStart),
                    count: copySamples
                )
                return
            }
        }

        guard frameCount > 0,
            sourceFrameOffset >= 0,
            destinationFrameOffset >= 0
        else {
            return
        }
        let sourceRightChannel = min(1, sourceChannelCount - 1)
        var globalChannelOffset = 0
        for bufferIndex in 0..<buffers.count {
            let bufferChannels = Int(buffers[bufferIndex].mNumberChannels)
            guard bufferChannels > 0,
                let data = buffers[bufferIndex].mData?
                    .assumingMemoryBound(to: Float.self)
            else {
                globalChannelOffset += max(bufferChannels, 0)
                continue
            }
            let destinationSampleCount =
                Int(buffers[bufferIndex].mDataByteSize)
                / MemoryLayout<Float>.stride
            let zeroStart = destinationFrameOffset * bufferChannels
            let zeroEnd = min(
                (destinationFrameOffset + frameCount) * bufferChannels,
                destinationSampleCount
            )
            if zeroStart < zeroEnd {
                data.advanced(by: zeroStart).update(
                    repeating: 0,
                    count: zeroEnd - zeroStart
                )
            }
            scatterMappedChannel(
                samples,
                sourceChannel: 0,
                sourceFrameOffset: sourceFrameOffset,
                sourceChannelCount: sourceChannelCount,
                localChannel: destinationLeftChannel - globalChannelOffset,
                destinationFrameOffset: destinationFrameOffset,
                frameCount: frameCount,
                bufferChannels: bufferChannels,
                destinationSampleCount: destinationSampleCount,
                into: data
            )
            scatterMappedChannel(
                samples,
                sourceChannel: sourceRightChannel,
                sourceFrameOffset: sourceFrameOffset,
                sourceChannelCount: sourceChannelCount,
                localChannel: destinationRightChannel - globalChannelOffset,
                destinationFrameOffset: destinationFrameOffset,
                frameCount: frameCount,
                bufferChannels: bufferChannels,
                destinationSampleCount: destinationSampleCount,
                into: data
            )
            globalChannelOffset += bufferChannels
        }
    }

    private static func scatterMappedChannel(
        _ samples: UnsafeBufferPointer<Float>,
        sourceChannel: Int,
        sourceFrameOffset: Int,
        sourceChannelCount: Int,
        localChannel: Int,
        destinationFrameOffset: Int,
        frameCount: Int,
        bufferChannels: Int,
        destinationSampleCount: Int,
        into data: UnsafeMutablePointer<Float>
    ) {
        guard localChannel >= 0, localChannel < bufferChannels else {
            return
        }
        for frameIndex in 0..<frameCount {
            let sourceIndex =
                (sourceFrameOffset + frameIndex)
                * sourceChannelCount + sourceChannel
            guard sourceIndex < samples.count else {
                continue
            }
            let destinationIndex =
                (destinationFrameOffset + frameIndex)
                * bufferChannels + localChannel
            guard destinationIndex < destinationSampleCount else {
                continue
            }
            data[destinationIndex] = samples[sourceIndex]
        }
    }

    static func missedRenderDeadlines(
        elapsedNanoseconds: UInt64,
        frameCount: Int,
        sampleRate: Double
    ) -> UInt64 {
        let expectedNanoseconds = renderPeriodNanoseconds(
            frameCount: frameCount,
            sampleRate: sampleRate
        )
        guard expectedNanoseconds > 0 else {
            return 0
        }
        let elapsedPeriods = elapsedNanoseconds / expectedNanoseconds
        return elapsedPeriods >= 2 ? elapsedPeriods - 1 : 0
    }

    static func renderOverranPeriod(
        elapsedNanoseconds: UInt64,
        frameCount: Int,
        sampleRate: Double
    ) -> Bool {
        let expectedNanoseconds = renderPeriodNanoseconds(
            frameCount: frameCount,
            sampleRate: sampleRate
        )
        return expectedNanoseconds > 0 && elapsedNanoseconds > expectedNanoseconds
    }

    static func renderPeriodNanoseconds(
        frameCount: Int,
        sampleRate: Double
    ) -> UInt64 {
        guard frameCount > 0,
            sampleRate.isFinite,
            sampleRate > 0
        else {
            return 0
        }
        return UInt64(
            max((Double(frameCount) * 1_000_000_000 / sampleRate).rounded(), 1)
        )
    }

    static func timestampSlopeAgrees(
        frameCount: Int,
        sampleRate: Double,
        sampleTimeDeltaFrames: Double,
        hostIntervalErrorNanoseconds: Int64,
        rateScalar: Double,
        rateScalarIsValid: Bool
    ) -> Bool {
        guard frameCount > 0,
            sampleRate.isFinite,
            sampleRate > 0,
            abs(sampleTimeDeltaFrames) < 0.5
        else {
            return false
        }
        if rateScalarIsValid,
            (!rateScalar.isFinite || abs(rateScalar - 1) > 0.01)
        {
            return false
        }
        let callbackPeriodNanoseconds = Double(frameCount) * 1_000_000_000 / sampleRate
        let toleranceNanoseconds = max(callbackPeriodNanoseconds * 0.25, 50_000)
        return abs(Double(hostIntervalErrorNanoseconds)) <= toleranceNanoseconds
    }

    static func deviceClockSlopeAgrees(
        sampleTimeDeltaFrames: Double,
        hostTimeDeltaNanoseconds: UInt64,
        nominalSampleRate: Double,
        rateScalar: Double,
        rateScalarIsValid: Bool
    ) -> Bool {
        guard sampleTimeDeltaFrames.isFinite,
            sampleTimeDeltaFrames > 0,
            hostTimeDeltaNanoseconds > 0,
            nominalSampleRate.isFinite,
            nominalSampleRate > 0
        else {
            return false
        }
        if rateScalarIsValid,
            (!rateScalar.isFinite || abs(rateScalar - 1) > 0.02)
        {
            return false
        }
        let expectedFrames =
            Double(hostTimeDeltaNanoseconds)
            * nominalSampleRate / 1_000_000_000
        guard expectedFrames >= 1 else {
            return false
        }
        return abs(sampleTimeDeltaFrames - expectedFrames) / expectedFrames <= 0.02
    }

    private static func deviceClockSlopeIsStable(
        deviceID: AudioObjectID,
        nominalSampleRate: Double,
        observationDuration: TimeInterval
    ) throws -> Bool {
        let first = try currentDeviceTime(deviceID: deviceID)
        Thread.sleep(forTimeInterval: observationDuration)
        let second = try currentDeviceTime(deviceID: deviceID)
        guard first.mFlags.contains(.sampleTimeValid),
            first.mFlags.contains(.hostTimeValid),
            second.mFlags.contains(.sampleTimeValid),
            second.mFlags.contains(.hostTimeValid),
            second.mHostTime > first.mHostTime
        else {
            return false
        }
        return deviceClockSlopeAgrees(
            sampleTimeDeltaFrames: second.mSampleTime - first.mSampleTime,
            hostTimeDeltaNanoseconds: AudioConvertHostTimeToNanos(
                second.mHostTime - first.mHostTime
            ),
            nominalSampleRate: nominalSampleRate,
            rateScalar: second.mRateScalar,
            rateScalarIsValid: second.mFlags.contains(.rateScalarValid)
        )
    }

    private static func currentDeviceTime(deviceID: AudioObjectID) throws -> AudioTimeStamp {
        var time = AudioTimeStamp()
        time.mFlags = [
            .sampleTimeValid,
            .hostTimeValid,
            .rateScalarValid,
        ]
        try checkOSStatus(
            AudioDeviceGetCurrentTime(deviceID, &time),
            operation: "AudioDeviceGetCurrentTime(headset qualification)"
        )
        return time
    }

    private static func latencyMetadata(deviceID: AudioObjectID) -> AudioDeviceLatencyMetadata {
        func frames(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32? {
            try? CoreAudioDeviceQuery.getUInt32Property(objectID: deviceID, selector: selector, scope: scope)
        }
        func canSetSafetyOffset(_ scope: AudioObjectPropertyScope) -> Bool? {
            var address = PropertyAddress(kAudioDevicePropertySafetyOffset, scope: scope)
            var isSettable = DarwinBoolean(false)
            guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr else { return nil }
            return isSettable.boolValue
        }
        let input = kAudioDevicePropertyScopeInput
        let output = kAudioDevicePropertyScopeOutput
        return AudioDeviceLatencyMetadata(
            objectID: deviceID,
            bufferFrameSize: frames(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal),
            inputStreamChannelCounts: try? CoreAudioDeviceQuery.streamChannelCounts(objectID: deviceID, scope: input),
            outputStreamChannelCounts: try? CoreAudioDeviceQuery.streamChannelCounts(objectID: deviceID, scope: output),
            inputLatencyFrames: frames(kAudioDevicePropertyLatency, input),
            inputSafetyOffsetFrames: frames(kAudioDevicePropertySafetyOffset, input),
            inputSafetyOffsetSettable: canSetSafetyOffset(input),
            outputLatencyFrames: frames(kAudioDevicePropertyLatency, output),
            outputSafetyOffsetFrames: frames(kAudioDevicePropertySafetyOffset, output),
            outputSafetyOffsetSettable: canSetSafetyOffset(output))
    }

    static func profileUpdateOutput(
        _ output: AudioOutputDevice?
    ) throws -> AudioOutputDevice {
        guard let output else {
            throw AudioEngineProfileUpdateUnavailable()
        }
        return output
    }

}
