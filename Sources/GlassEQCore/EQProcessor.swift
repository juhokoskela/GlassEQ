import Foundation

public enum EQRenderConfigurationError: Error, Equatable, Sendable {
    case numericallyUnsafe
}

public struct EQChannelConfiguration: Equatable, Sendable {
    public var preampLinearGain: Float
    public var coefficients: [BiquadCoefficients]

    public init(
        preampDB: Double,
        filters: [EQFilter],
        sampleRate: Double,
        maximumUsableFrequency: Double? = nil
    ) {
        self.preampLinearGain = Float(pow(10, preampDB / 20))
        self.coefficients = BiquadCoefficients.enabled(
            for: filters, sampleRate: sampleRate, maximumUsableFrequency: maximumUsableFrequency)
    }
}

public struct EQConfiguration: Equatable, Sendable {
    public var sampleRate: Double
    public var maximumUsableFrequency: Double
    public var channelCount: Int
    public var preampLinearGain: Float
    public var coefficients: [BiquadCoefficients]
    public var channelConfigurations: [EQChannelConfiguration]
    public var convolutionSources: [EQConvolutionSource?]
    public var usesConvolution: Bool
    public var isBypassed: Bool

    public init(
        profile: EQProfile,
        sampleRate: Double,
        channelCount: Int,
        maximumUsableFrequency: Double? = nil
    ) {
        self.sampleRate = sampleRate
        self.maximumUsableFrequency = min(
            EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate),
            maximumUsableFrequency ?? .greatestFiniteMagnitude
        )
        self.channelCount = max(channelCount, 1)
        let ceiling = self.maximumUsableFrequency
        func channel(_ settings: EQChannelSettings) -> EQChannelConfiguration {
            EQChannelConfiguration(
                preampDB: settings.preampDB, filters: settings.filters, sampleRate: sampleRate,
                maximumUsableFrequency: ceiling)
        }
        let linked = channel(profile[channel: .linked])
        self.preampLinearGain = linked.preampLinearGain
        self.coefficients = linked.coefficients
        self.channelConfigurations = Array(repeating: linked, count: self.channelCount)
        self.usesConvolution = profile.mode == .convolution
        self.convolutionSources = Array(
            repeating: usesConvolution ? profile.convolution : nil, count: self.channelCount)
        self.isBypassed = profile.isBypassed
        if profile.channelMode == .stereo {
            for (index, position) in profile.activeChannels.prefix(self.channelCount).enumerated() {
                let settings = profile[channel: position]
                self.channelConfigurations[index] = channel(settings)
                self.convolutionSources[index] = usesConvolution ? settings.convolution : nil
            }
        }
    }
}

private struct RenderChannel: Sendable {
    let gain: Float
    let filterIndices: [Int]
}

public struct EQRenderConfiguration: Sendable {
    public let configuration: EQConfiguration
    fileprivate let coefficients: [BiquadCoefficients]
    fileprivate let channels: [RenderChannel]
    let convolutionKernels: [PreparedConvolutionKernel]

    public init(
        profile: EQProfile,
        sampleRate: Double,
        channelCount: Int,
        maximumUsableFrequency: Double? = nil
    ) {
        self.init(
            configuration: EQConfiguration(
                profile: profile,
                sampleRate: sampleRate,
                channelCount: channelCount,
                maximumUsableFrequency: maximumUsableFrequency
            ))
    }

    public init(configuration: EQConfiguration) {
        self.init(
            configuration: configuration,
            kernels: (try? Self.makeConvolutionKernels(configuration: configuration)) ?? [])
    }

    public static func prepare(
        profile: EQProfile,
        sampleRate: Double,
        channelCount: Int,
        maximumUsableFrequency: Double? = nil
    ) throws -> EQRenderConfiguration {
        let configuration = EQConfiguration(
            profile: profile, sampleRate: sampleRate, channelCount: channelCount,
            maximumUsableFrequency: maximumUsableFrequency
        )
        let renderConfiguration = try Self(
            configuration: configuration, kernels: makeConvolutionKernels(configuration: configuration))
        guard renderConfiguration.isNumericallySafe else {
            throw EQRenderConfigurationError.numericallyUnsafe
        }
        return renderConfiguration
    }

    private init(configuration: EQConfiguration, kernels: [PreparedConvolutionKernel]) {
        self.configuration = configuration
        self.convolutionKernels = kernels
        var coefficients: [BiquadCoefficients] = []
        self.channels = configuration.channelConfigurations.map { channel in
            let start = coefficients.count
            coefficients.append(contentsOf: channel.coefficients)
            // The first section also flushes tiny and nonfinite input. Later identity sections
            // receive an already flushed sample. State slots stay aligned across profile edits.
            let indices = channel.coefficients.indices.compactMap { index in
                index == 0 || channel.coefficients[index] != .identity ? start + index : nil
            }
            return RenderChannel(gain: channel.preampLinearGain, filterIndices: indices)
        }
        self.coefficients = coefficients
    }

    public var isNumericallySafe: Bool {
        configuration.sampleRate.isFinite
            && configuration.sampleRate > 0
            && configuration.channelCount > 0
            && channels.allSatisfy { $0.gain.isFinite && $0.gain >= 0 }
            && coefficients.allSatisfy(\.isNumericallySafe)
            && (!configuration.usesConvolution
                || configuration.isBypassed
                || convolutionKernels.count == configuration.channelCount)
    }

    private static func makeConvolutionKernels(
        configuration: EQConfiguration
    ) throws -> [PreparedConvolutionKernel] {
        guard configuration.usesConvolution, !configuration.isBypassed else {
            return []
        }

        var preparedSources: [(source: EQConvolutionSource, kernel: PreparedConvolutionKernel)] = []
        return try configuration.convolutionSources.map { source in
            guard let source else {
                throw MinimumPhaseFIRCompilerError.insufficientPoints
            }
            let kernel: PreparedConvolutionKernel
            if let prepared = preparedSources.first(where: { $0.source == source }) {
                kernel = prepared.kernel
            } else {
                switch source {
                case .magnitudeCurve(let curve):
                    guard curve.synthesisVersion == MinimumPhaseFIRCompiler.synthesisVersion else {
                        throw MinimumPhaseFIRCompilerError.invalidPoint
                    }
                    kernel = try PreparedConvolutionKernel(
                        impulseResponse: MinimumPhaseFIRCompiler.compile(
                            points: curve.points,
                            sampleRate: configuration.sampleRate,
                            maximumUsableFrequency: configuration.maximumUsableFrequency
                        )
                    )
                case .impulseResponse(let impulse):
                    guard abs(impulse.sampleRate - configuration.sampleRate) < 0.5 else {
                        throw HybridConvolverError.sampleRateMismatch(
                            source: impulse.sampleRate,
                            destination: configuration.sampleRate
                        )
                    }
                    kernel = try PreparedConvolutionKernel(
                        impulseResponse: impulse.samples
                    )
                }
                preparedSources.append((source, kernel))
            }
            return kernel
        }
    }

}

public struct EQRenderWorkTiming: Equatable, Sendable {
    public var directHeadHostTicks: UInt64
    public var tailScheduledWorkHostTicks: UInt64
    public var tailCompletionObservations: UInt64
    public var minimumTailCompletionSlackFrames: Int
    public var tailDeadlineMisses: UInt64

    public init(
        directHeadHostTicks: UInt64 = 0,
        tailScheduledWorkHostTicks: UInt64 = 0,
        tailCompletionObservations: UInt64 = 0,
        minimumTailCompletionSlackFrames: Int = 0,
        tailDeadlineMisses: UInt64 = 0
    ) {
        self.directHeadHostTicks = directHeadHostTicks
        self.tailScheduledWorkHostTicks = tailScheduledWorkHostTicks
        self.tailCompletionObservations = tailCompletionObservations
        self.minimumTailCompletionSlackFrames = minimumTailCompletionSlackFrames
        self.tailDeadlineMisses = tailDeadlineMisses
    }

    mutating func merge(_ other: EQRenderWorkTiming) {
        directHeadHostTicks &+= other.directHeadHostTicks
        tailScheduledWorkHostTicks &+= other.tailScheduledWorkHostTicks
        tailDeadlineMisses &+= other.tailDeadlineMisses
        if other.tailCompletionObservations > 0 {
            if tailCompletionObservations == 0 {
                minimumTailCompletionSlackFrames = other.minimumTailCompletionSlackFrames
            } else {
                minimumTailCompletionSlackFrames = min(
                    minimumTailCompletionSlackFrames,
                    other.minimumTailCompletionSlackFrames
                )
            }
            tailCompletionObservations &+= other.tailCompletionObservations
        }
    }
}

struct EQLinearRenderDiagnostics: Equatable, Sendable {
    var nonFiniteSamples: UInt64
    var workTiming: EQRenderWorkTiming

    init(
        nonFiniteSamples: UInt64 = 0,
        workTiming: EQRenderWorkTiming = EQRenderWorkTiming()
    ) {
        self.nonFiniteSamples = nonFiniteSamples
        self.workTiming = workTiming
    }
}

public struct EQProcessor: ~Copyable, Sendable {
    public var configuration: EQConfiguration { prepared.configuration }
    private var prepared: EQRenderConfiguration
    private var states: [RenderBiquadState]
    private var convolvers: ConvolverBank

    public var requiredWarmupFrames: Int {
        configuration.usesConvolution && !configuration.isBypassed
            ? PreparedConvolutionKernel.tapCount - 1
            : 0
    }

    public init(configuration: EQConfiguration) {
        self.init(renderConfiguration: EQRenderConfiguration(configuration: configuration))
    }

    /// Allocates and prewarms exclusive mutable state; call outside the render callback.
    public init(renderConfiguration: EQRenderConfiguration) {
        self.prepared = renderConfiguration
        self.states = Array(repeating: RenderBiquadState(), count: renderConfiguration.coefficients.count)
        self.convolvers = ConvolverBank(kernels: renderConfiguration.convolutionKernels)
    }

    public mutating func update(configuration: EQConfiguration) {
        applyPreparedConfiguration(EQRenderConfiguration(configuration: configuration))
    }

    /// Replaces owned render storage; call outside the render callback.
    public mutating func applyPreparedConfiguration(_ renderConfiguration: EQRenderConfiguration) {
        if configuration.channelCount != renderConfiguration.configuration.channelCount
            || configuration.sampleRate != renderConfiguration.configuration.sampleRate
            || !configuration.channelConfigurations.elementsEqual(
                renderConfiguration.configuration.channelConfigurations,
                by: { $0.coefficients.count == $1.coefficients.count })
        {
            states = Array(repeating: RenderBiquadState(), count: renderConfiguration.coefficients.count)
        } else {
            for index in states.indices where prepared.coefficients[index] != renderConfiguration.coefficients[index] {
                states[index] = RenderBiquadState()
            }
        }
        prepared = renderConfiguration
        convolvers = ConvolverBank(kernels: renderConfiguration.convolutionKernels)
    }

    public mutating func processInterleaved(_ samples: inout [Float], channelCount: Int) {
        guard !configuration.isBypassed else {
            return
        }

        let sourceChannelCount = max(channelCount, 1)
        let frameCount = samples.count / sourceChannelCount
        samples.withUnsafeMutableBufferPointer {
            _ = processInterleavedWithDiagnostics($0, frameCount: frameCount, channelCount: sourceChannelCount)
        }

        let remainingSampleStart = frameCount * sourceChannelCount
        if remainingSampleStart < samples.count {
            for channel in 0..<(samples.count - remainingSampleStart) {
                samples[remainingSampleStart + channel] = processSample(
                    samples[remainingSampleStart + channel], channel: channel)
            }
        }
    }

    public mutating func processInterleavedWithDiagnostics(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> UInt64 {
        renderProtected(samples, frameCount: frameCount, channelCount: channelCount).saturatedSamples
    }

    mutating func renderProtected(
        _ samples: UnsafeMutableBufferPointer<Float>, frameCount: Int, channelCount: Int
    ) -> (saturatedSamples: UInt64, workTiming: EQRenderWorkTiming) {
        let channels = max(channelCount, 1)
        let frames = min(frameCount, samples.count / channels)
        guard !configuration.isBypassed, frames > 0 else { return (0, EQRenderWorkTiming()) }

        if configuration.usesConvolution {
            let diagnostics = processConvolutionInterleavedLinearly(samples, frameCount: frames, channelCount: channels)
            let saturated = Self.protectInterleavedWithDiagnostics(samples, frameCount: frames, channelCount: channels)
            return (diagnostics.nonFiniteSamples &+ saturated, diagnostics.workTiming)
        }
        let saturated = processBiquads(samples, frameCount: frames, channelCount: channels, protectOutput: true)
        return (saturated, EQRenderWorkTiming())
    }

    mutating func processInterleavedLinearlyWithDiagnostics(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> EQLinearRenderDiagnostics {
        let sourceChannelCount = max(channelCount, 1)
        let availableFrames = min(frameCount, samples.count / sourceChannelCount)
        guard availableFrames > 0 else {
            return EQLinearRenderDiagnostics()
        }

        if configuration.isBypassed {
            return Self.sanitizeBypassSamples(
                samples,
                sampleCount: availableFrames * sourceChannelCount
            )
        }

        if configuration.usesConvolution {
            return processConvolutionInterleavedLinearly(
                samples,
                frameCount: availableFrames,
                channelCount: sourceChannelCount
            )
        }

        let nonFinite = processBiquads(
            samples, frameCount: availableFrames, channelCount: sourceChannelCount, protectOutput: false)
        return EQLinearRenderDiagnostics(nonFiniteSamples: nonFinite)
    }

    mutating func renderComparisonMix(
        _ samples: UnsafeMutableBufferPointer<Float>, original: UnsafeBufferPointer<Float>,
        frameCount: Int, channelCount: Int, referenceWeight: Float, gains: ProgrammeLoudnessGains
    ) -> EQLinearRenderDiagnostics {
        if referenceWeight == 1 {
            let nonFinite = forEachFiltersOffSample(in: original, frameCount: frameCount, channelCount: channelCount) {
                index, value in samples[index] = value * gains.reference
            }
            return EQLinearRenderDiagnostics(nonFiniteSamples: nonFinite)
        }

        var diagnostics = processInterleavedLinearlyWithDiagnostics(
            samples, frameCount: frameCount, channelCount: channelCount)
        if referenceWeight == 0 {
            if gains.equalized != 1 {
                for index in 0..<(frameCount * channelCount) { samples[index] *= gains.equalized }
            }
        } else {
            let equalizedGain = gains.equalized * (1 - referenceWeight)
            let referenceGain = gains.reference * referenceWeight
            diagnostics.nonFiniteSamples &+= forEachFiltersOffSample(
                in: original, frameCount: frameCount, channelCount: channelCount
            ) { index, value in
                samples[index] = samples[index] * equalizedGain + value * referenceGain
            }
        }
        return diagnostics
    }

    func forEachFiltersOffSample(
        in samples: UnsafeBufferPointer<Float>, frameCount: Int, channelCount: Int,
        _ write: (Int, Float) -> Void
    ) -> UInt64 {
        var nonFiniteSamples: UInt64 = 0
        for channel in 0..<channelCount {
            let gain = channel < prepared.channels.count ? prepared.channels[channel].gain : 1
            var index = channel
            for _ in 0..<frameCount {
                let value = samples[index] * gain
                if value.isFinite {
                    write(index, value)
                } else {
                    write(index, 0)
                    nonFiniteSamples += 1
                }
                index += channelCount
            }
        }
        return nonFiniteSamples
    }

    static func protectInterleavedWithDiagnostics(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> UInt64 {
        let channels = max(channelCount, 1)
        let sampleCount = min(max(frameCount, 0) * channels, samples.count)
        var saturatedSamples: UInt64 = 0
        for index in 0..<sampleCount {
            let protected = saturate(samples[index])
            samples[index] = protected.sample
            if protected.saturated {
                saturatedSamples += 1
            }
        }
        return saturatedSamples
    }

    public mutating func processSample(_ input: Float, channel: Int) -> Float {
        processSampleWithDiagnostics(input, channel: channel).sample
    }

    public mutating func processSampleWithDiagnostics(_ input: Float, channel: Int) -> (sample: Float, saturated: Bool)
    {
        guard !configuration.isBypassed else {
            return (input, false)
        }

        guard channel >= 0, channel < prepared.channels.count else {
            return (input, false)
        }
        if configuration.usesConvolution {
            guard channel < convolvers.count else {
                return (0, true)
            }
            let processed = convolvers[channel].processSample(
                input * prepared.channels[channel].gain
            )
            let protected = Self.saturate(processed.sample)
            return (
                protected.sample,
                processed.encounteredNonFinite || protected.saturated
            )
        }
        var sample = input
        let count = withUnsafeMutablePointer(to: &sample) { pointer in
            prepared.coefficients.withUnsafeBufferPointer { coefficients in
                states.withUnsafeMutableBufferPointer { states in
                    Self.processBiquadChannel(
                        UnsafeMutableBufferPointer(start: pointer, count: 1), frameCount: 1,
                        offset: 0, stride: 1, channel: prepared.channels[channel],
                        coefficients: coefficients, states: states, protectOutput: true)
                }
            }
        }
        return (sample, count != 0)
    }

    private mutating func processBiquads(
        _ samples: UnsafeMutableBufferPointer<Float>, frameCount: Int, channelCount: Int, protectOutput: Bool
    ) -> UInt64 {
        let channels = min(channelCount, prepared.channels.count)
        return prepared.coefficients.withUnsafeBufferPointer { coefficients in
            states.withUnsafeMutableBufferPointer { states in
                var count: UInt64 = 0
                for channel in 0..<channels {
                    count += Self.processBiquadChannel(
                        samples, frameCount: frameCount, offset: channel, stride: channelCount,
                        channel: prepared.channels[channel],
                        coefficients: coefficients, states: states, protectOutput: protectOutput)
                }
                return count
            }
        }
    }

    private static func processBiquadChannel(
        _ samples: UnsafeMutableBufferPointer<Float>, frameCount: Int, offset: Int, stride: Int,
        channel: RenderChannel,
        coefficients: UnsafeBufferPointer<BiquadCoefficients>,
        states: UnsafeMutableBufferPointer<RenderBiquadState>,
        protectOutput: Bool
    ) -> UInt64 {
        // Reuse each section's coefficients and state across four consecutive frames in sample order.
        @inline(__always) func renderBlock(at start: Int, frames: Int) -> UInt64 {
            var values = InlineArray<4, Float>(repeating: 0)
            var nonFinite = InlineArray<4, Bool>(repeating: false)
            for frame in 0..<frames {
                let value = samples[start + frame * stride] * channel.gain
                if !protectOutput, !value.isFinite {
                    nonFinite[frame] = true
                } else {
                    values[frame] = value
                }
            }
            for filter in channel.filterIndices {
                let sectionCoefficients = coefficients[filter]
                var state = states[filter]
                for frame in 0..<frames {
                    if protectOutput {
                        values[frame] = state.process(values[frame], coefficients: sectionCoefficients)
                    } else {
                        let result = state.processWithDiagnostics(values[frame], coefficients: sectionCoefficients)
                        values[frame] = result.sample
                        nonFinite[frame] = nonFinite[frame] || result.encounteredNonFinite
                    }
                }
                states[filter] = state
            }
            var count: UInt64 = 0
            for frame in 0..<frames {
                if protectOutput {
                    let result = saturate(values[frame])
                    values[frame] = result.sample
                    if result.saturated { count += 1 }
                } else if nonFinite[frame] {
                    count += 1
                }
                samples[start + frame * stride] = values[frame]
            }
            return count
        }

        var count: UInt64 = 0
        var index = offset
        var remaining = frameCount
        while remaining >= 4 {
            count += renderBlock(at: index, frames: 4)
            index += 4 * stride
            remaining -= 4
        }
        if remaining > 0 {
            count += renderBlock(at: index, frames: remaining)
        }
        return count
    }

    private mutating func processConvolutionInterleavedLinearly(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> EQLinearRenderDiagnostics {
        var diagnostics = EQLinearRenderDiagnostics()
        let channels = min(channelCount, prepared.channels.count)
        for channel in 0..<channels {
            guard channel < convolvers.count else {
                diagnostics.nonFiniteSamples += UInt64(frameCount)
                var sampleIndex = channel
                for _ in 0..<frameCount {
                    samples[sampleIndex] = 0
                    sampleIndex += channelCount
                }
                continue
            }
            let channelDiagnostics = convolvers[channel].processInterleavedChannel(
                samples,
                frameCount: frameCount,
                channel: channel,
                channelCount: channelCount,
                preampLinearGain: prepared.channels[channel].gain
            )
            diagnostics.nonFiniteSamples &+= channelDiagnostics.nonFiniteSamples
            diagnostics.workTiming.merge(channelDiagnostics.workTiming)
        }
        return diagnostics
    }

    private static func sanitizeBypassSamples(
        _ samples: UnsafeMutableBufferPointer<Float>,
        sampleCount: Int
    ) -> EQLinearRenderDiagnostics {
        var diagnostics = EQLinearRenderDiagnostics()
        for index in 0..<min(max(sampleCount, 0), samples.count) where !samples[index].isFinite {
            samples[index] = 0
            diagnostics.nonFiniteSamples += 1
        }
        return diagnostics
    }

    @inlinable
    package static func saturate(_ value: Float) -> (sample: Float, saturated: Bool) {
        guard value.isFinite else {
            return (0, true)
        }
        let threshold: Float = 0.98
        let magnitude = abs(value)
        guard magnitude > threshold else {
            return (value, false)
        }
        let limited = threshold + (1 - threshold) * tanh((magnitude - threshold) / (1 - threshold))
        return (value < 0 ? -limited : limited, true)
    }

}

// Each slot owns one noncopyable convolver. Construction and destruction belong to the control
// thread; the render thread only borrows slots through the processor's exclusive mutation.
// Swift 6.4 emits references to this metadata when inlining processor destruction in clients.
@usableFromInline
struct ConvolverBank: ~Copyable, @unchecked Sendable {
    private let storage: UnsafeMutableBufferPointer<RealtimeHybridConvolver>

    init(kernels: [PreparedConvolutionKernel]) {
        guard !kernels.isEmpty else {
            storage = UnsafeMutableBufferPointer(start: nil, count: 0)
            return
        }
        storage = .allocate(capacity: kernels.count)
        for index in kernels.indices {
            storage.initializeElement(at: index, to: RealtimeHybridConvolver(kernel: kernels[index]))
        }
    }

    deinit {
        storage.deinitialize()
        storage.deallocate()
    }

    var count: Int { storage.count }

    // SwiftLint does not recognize uses of these borrowing and mutating accessors.
    // swiftlint:disable unused_declaration
    subscript(index: Int) -> RealtimeHybridConvolver {
        _read { yield storage[index] }
        _modify { yield &storage[index] }
    }
    // swiftlint:enable unused_declaration
}
