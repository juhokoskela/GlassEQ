public struct AudioDurationPercentiles: Codable, Equatable, Sendable {
    public var observations: UInt64
    public var p50Nanoseconds: UInt64
    public var p99Nanoseconds: UInt64
    public var p999Nanoseconds: UInt64
    public var p9999Nanoseconds: UInt64
    public var maximumNanoseconds: UInt64

    public init(
        observations: UInt64 = 0,
        p50Nanoseconds: UInt64 = 0,
        p99Nanoseconds: UInt64 = 0,
        p999Nanoseconds: UInt64 = 0,
        p9999Nanoseconds: UInt64 = 0,
        maximumNanoseconds: UInt64 = 0
    ) {
        self.observations = observations
        self.p50Nanoseconds = p50Nanoseconds
        self.p99Nanoseconds = p99Nanoseconds
        self.p999Nanoseconds = p999Nanoseconds
        self.p9999Nanoseconds = p9999Nanoseconds
        self.maximumNanoseconds = maximumNanoseconds
    }
}

public struct AudioDurationSummary: Codable, Equatable, Sendable {
    public var observations: UInt64
    public var minimumNanoseconds: UInt64
    public var maximumNanoseconds: UInt64
    public var averageNanoseconds: Double

    public init(
        observations: UInt64 = 0,
        minimumNanoseconds: UInt64 = 0,
        maximumNanoseconds: UInt64 = 0,
        averageNanoseconds: Double = 0
    ) {
        self.observations = observations
        self.minimumNanoseconds = minimumNanoseconds
        self.maximumNanoseconds = maximumNanoseconds
        self.averageNanoseconds = averageNanoseconds
    }
}

public struct AudioRenderTimingMetrics: Codable, Equatable, Sendable {
    public var callbackStartLateness: AudioDurationPercentiles
    public var directHead: AudioDurationPercentiles
    public var tailWork: AudioDurationPercentiles
    public var totalRender: AudioDurationPercentiles
    public var completionLateness: AudioDurationPercentiles
    public var tailCompletionObservations: UInt64
    public var minimumTailCompletionSlackFrames: Int
    public var tailDeadlineMisses: UInt64

    public init(
        callbackStartLateness: AudioDurationPercentiles = AudioDurationPercentiles(),
        directHead: AudioDurationPercentiles = AudioDurationPercentiles(),
        tailWork: AudioDurationPercentiles = AudioDurationPercentiles(),
        totalRender: AudioDurationPercentiles = AudioDurationPercentiles(),
        completionLateness: AudioDurationPercentiles = AudioDurationPercentiles(),
        tailCompletionObservations: UInt64 = 0,
        minimumTailCompletionSlackFrames: Int = 0,
        tailDeadlineMisses: UInt64 = 0
    ) {
        self.callbackStartLateness = callbackStartLateness
        self.directHead = directHead
        self.tailWork = tailWork
        self.totalRender = totalRender
        self.completionLateness = completionLateness
        self.tailCompletionObservations = tailCompletionObservations
        self.minimumTailCompletionSlackFrames = minimumTailCompletionSlackFrames
        self.tailDeadlineMisses = tailDeadlineMisses
    }
}

public struct AudioCallbackSizeObservation: Codable, Equatable, Sendable {
    public var frameCount: Int?
    public var observations: UInt64

    public init(frameCount: Int?, observations: UInt64) {
        self.frameCount = frameCount
        self.observations = observations
    }
}

public struct AudioEngineMetrics: Codable, Equatable, Sendable {
    public var capturedFrames: UInt64
    public var playedFrames: UInt64
    public var playbackUnderrunEvents: UInt64
    public var playbackUnderrunFrames: UInt64
    public var droppedInputFrames: UInt64
    public var saturatedSamples: UInt64
    public var inputTimestampDiscontinuities: UInt64
    public var outputTimestampDiscontinuities: UInt64
    public var pairedTimestampDiscontinuities: UInt64
    public var qualifyingPairedTimestampDiscontinuities: UInt64
    public var lastInputTimestampJumpFrames: Double
    public var lastOutputTimestampJumpFrames: Double
    public var lastInputHostIntervalErrorNanoseconds: Int64
    public var lastOutputHostIntervalErrorNanoseconds: Int64
    public var timestampJumpInterval: AudioDurationSummary
    public var maximumCaptureCallbackFrames: Int
    public var maximumPlaybackCallbackFrames: Int
    public var captureCallbackSizeObservations: [AudioCallbackSizeObservation]
    public var playbackCallbackSizeObservations: [AudioCallbackSizeObservation]
    public var renderDeadlineMisses: UInt64
    public var callbackStartStarvations: UInt64
    public var renderOverruns: UInt64
    public var tapToOutputLatency: AudioDurationSummary
    public var inputAge: AudioDurationSummary
    public var outputLead: AudioDurationSummary
    public var renderTiming: AudioRenderTimingMetrics

    public init(
        capturedFrames: UInt64 = 0,
        playedFrames: UInt64 = 0,
        playbackUnderrunEvents: UInt64 = 0,
        playbackUnderrunFrames: UInt64 = 0,
        droppedInputFrames: UInt64 = 0,
        saturatedSamples: UInt64 = 0,
        inputTimestampDiscontinuities: UInt64 = 0,
        outputTimestampDiscontinuities: UInt64 = 0,
        pairedTimestampDiscontinuities: UInt64 = 0,
        qualifyingPairedTimestampDiscontinuities: UInt64 = 0,
        lastInputTimestampJumpFrames: Double = 0,
        lastOutputTimestampJumpFrames: Double = 0,
        lastInputHostIntervalErrorNanoseconds: Int64 = 0,
        lastOutputHostIntervalErrorNanoseconds: Int64 = 0,
        timestampJumpInterval: AudioDurationSummary = AudioDurationSummary(),
        maximumCaptureCallbackFrames: Int = 0,
        maximumPlaybackCallbackFrames: Int = 0,
        captureCallbackSizeObservations: [AudioCallbackSizeObservation] = [],
        playbackCallbackSizeObservations: [AudioCallbackSizeObservation] = [],
        renderDeadlineMisses: UInt64 = 0,
        callbackStartStarvations: UInt64 = 0,
        renderOverruns: UInt64 = 0,
        tapToOutputLatency: AudioDurationSummary = AudioDurationSummary(),
        inputAge: AudioDurationSummary = AudioDurationSummary(),
        outputLead: AudioDurationSummary = AudioDurationSummary(),
        renderTiming: AudioRenderTimingMetrics = AudioRenderTimingMetrics()
    ) {
        self.capturedFrames = capturedFrames
        self.playedFrames = playedFrames
        self.playbackUnderrunEvents = playbackUnderrunEvents
        self.playbackUnderrunFrames = playbackUnderrunFrames
        self.droppedInputFrames = droppedInputFrames
        self.saturatedSamples = saturatedSamples
        self.inputTimestampDiscontinuities = inputTimestampDiscontinuities
        self.outputTimestampDiscontinuities = outputTimestampDiscontinuities
        self.pairedTimestampDiscontinuities = pairedTimestampDiscontinuities
        self.qualifyingPairedTimestampDiscontinuities = qualifyingPairedTimestampDiscontinuities
        self.lastInputTimestampJumpFrames = lastInputTimestampJumpFrames
        self.lastOutputTimestampJumpFrames = lastOutputTimestampJumpFrames
        self.lastInputHostIntervalErrorNanoseconds = lastInputHostIntervalErrorNanoseconds
        self.lastOutputHostIntervalErrorNanoseconds = lastOutputHostIntervalErrorNanoseconds
        self.timestampJumpInterval = timestampJumpInterval
        self.maximumCaptureCallbackFrames = maximumCaptureCallbackFrames
        self.maximumPlaybackCallbackFrames = maximumPlaybackCallbackFrames
        self.captureCallbackSizeObservations = captureCallbackSizeObservations
        self.playbackCallbackSizeObservations = playbackCallbackSizeObservations
        self.renderDeadlineMisses = renderDeadlineMisses
        self.callbackStartStarvations = callbackStartStarvations
        self.renderOverruns = renderOverruns
        self.tapToOutputLatency = tapToOutputLatency
        self.inputAge = inputAge
        self.outputLead = outputLead
        self.renderTiming = renderTiming
    }
}
