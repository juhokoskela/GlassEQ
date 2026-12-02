/// Move the retired processor into off-thread reclamation before leaving the callback.
public struct EQTransitionRenderResult: ~Copyable, Sendable {
    public var saturatedSamples: UInt64
    public var completedTransition: Bool
    public var retiredProcessor: EQProcessor?
    /// Blend frame at the start of this buffer. A negative value counts down the remaining warm-up.
    public var blendStartFrame: Int?
    public var blendFrameCount: Int
    public var programmeComparison: EQProgrammeComparisonSnapshot
    public var workTiming: EQRenderWorkTiming

    public init(
        saturatedSamples: UInt64 = 0,
        completedTransition: Bool = false,
        retiredProcessor: consuming EQProcessor? = nil,
        blendStartFrame: Int? = nil,
        blendFrameCount: Int = 0,
        programmeComparison: EQProgrammeComparisonSnapshot = EQProgrammeComparisonSnapshot(),
        workTiming: EQRenderWorkTiming = EQRenderWorkTiming()
    ) {
        self.saturatedSamples = saturatedSamples
        self.completedTransition = completedTransition
        self.retiredProcessor = retiredProcessor
        self.blendStartFrame = blendStartFrame
        self.blendFrameCount = blendFrameCount
        self.programmeComparison = programmeComparison
        self.workTiming = workTiming
    }

    @inlinable
    @inline(__always)
    public func incomingBlendWeight(frameOffset: Int) -> Float {
        guard let blendStartFrame, blendFrameCount > 0 else { return 0 }
        let (frame, overflow) = blendStartFrame.addingReportingOverflow(max(frameOffset, 0))
        return overflow ? 1 : Self.blendWeight(frame: frame, count: blendFrameCount)
    }

    @usableFromInline
    @inline(__always)
    package static func blendWeight(frame: Int, count: Int) -> Float {
        guard frame >= 0 else { return 0 }
        guard count > 1, frame < count - 1 else { return 1 }
        let progress = Float(frame) / Float(count - 1)
        return progress * progress * (3 - 2 * progress)
    }
}

public struct RealtimeEQTransition: ~Copyable, Sendable {
    public static let defaultWarmupSeconds = 0.020
    public static let defaultBlendSeconds = 0.010

    private var activeProcessor: EQProcessor
    private var incomingProcessor: EQProcessor?
    // The incoming bank can start a new comparison while the active bank is leaving its comparison.
    private var comparesActiveProcessor = false
    private var incomingComparisonSelection: EQProgrammeComparisonSelection?
    private var alternateSamples: [Float]
    private let channelCount: Int
    private let warmupFrameCount: Int
    private let blendFrameCount: Int
    private var warmupFramesRemaining = 0
    private var blendedFrames = 0
    private var comparisonSelection = EQProgrammeComparisonSelection.equalized
    private var comparisonSelectionStartWeight: Float = 0
    private var comparisonSelectionWeight: Float = 0
    private var comparisonSelectionBlendedFrames = 0
    private var programmeLoudnessMatcher: RealtimeProgrammeLoudnessMatcher

    public init(
        activeProcessor: consuming EQProcessor,
        maximumFrameCount: Int,
        channelCount: Int,
        sampleRate: Double,
        warmupSeconds: Double = Self.defaultWarmupSeconds,
        blendSeconds: Double = Self.defaultBlendSeconds
    ) {
        let validSampleRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        let validWarmup =
            warmupSeconds.isFinite && warmupSeconds >= 0
            ? warmupSeconds
            : Self.defaultWarmupSeconds
        let validBlend =
            blendSeconds.isFinite && blendSeconds > 0
            ? blendSeconds
            : Self.defaultBlendSeconds
        self.activeProcessor = activeProcessor
        self.channelCount = max(channelCount, 1)
        self.alternateSamples = Array(
            repeating: 0,
            count: max(maximumFrameCount, 1) * max(channelCount, 1)
        )
        self.warmupFrameCount = max(Int((validSampleRate * validWarmup).rounded()), 0)
        self.blendFrameCount = max(Int((validSampleRate * validBlend).rounded()), 1)
        self.programmeLoudnessMatcher = RealtimeProgrammeLoudnessMatcher(
            sampleRate: validSampleRate,
            channelCount: self.channelCount
        )
    }

    public var isTransitioning: Bool {
        incomingProcessor != nil
    }

    package var canWithdrawIncomingComparison: Bool {
        // The first blend sample still has zero incoming weight.
        incomingComparisonSelection != nil && blendedFrames <= 1
    }

    /// Returns the unheard bank to its publication slot for off-thread reclamation.
    package mutating func withdrawIncomingComparison(into slot: inout EQProcessor?) {
        precondition(canWithdrawIncomingComparison && slot == nil)
        incomingComparisonSelection = nil
        swap(&slot, &incomingProcessor)
    }

    public var isProgrammeComparisonActive: Bool {
        comparesActiveProcessor || incomingComparisonSelection != nil
    }

    /// Takes the prepared processor only on success. A rejected candidate remains with the
    /// caller for retirement outside the render callback.
    @discardableResult
    public mutating func beginTransition(to processor: inout EQProcessor?) -> Bool {
        guard incomingProcessor == nil,
            processor?.configuration.sampleRate == activeProcessor.configuration.sampleRate,
            processor?.configuration.channelCount == activeProcessor.configuration.channelCount
        else {
            return false
        }
        swap(&incomingProcessor, &processor)
        warmupFramesRemaining = max(warmupFrameCount, incomingProcessor?.requiredWarmupFrames ?? 0)
        blendedFrames = 0
        return true
    }

    /// Compares the draft with filters off at the same per-channel preamp.
    @discardableResult
    public mutating func beginProgrammeComparison(equalizedProcessor: inout EQProcessor?) -> Bool {
        guard equalizedProcessor?.configuration.isBypassed == false,
            beginTransition(to: &equalizedProcessor)
        else {
            return false
        }
        incomingComparisonSelection = .equalized
        return true
    }

    public mutating func setProgrammeComparisonSelection(
        _ selection: EQProgrammeComparisonSelection
    ) {
        if incomingComparisonSelection != nil {
            incomingComparisonSelection = selection
        } else if comparesActiveProcessor, incomingProcessor == nil {
            selectActiveComparisonBranch(selection)
        }
    }

    private mutating func selectActiveComparisonBranch(_ selection: EQProgrammeComparisonSelection) {
        guard selection != comparisonSelection else {
            return
        }
        comparisonSelection = selection
        comparisonSelectionStartWeight = comparisonSelectionWeight
        comparisonSelectionBlendedFrames = 0
    }

    public var programmeComparisonSnapshot: EQProgrammeComparisonSnapshot {
        guard isProgrammeComparisonActive else {
            return EQProgrammeComparisonSnapshot()
        }
        return EQProgrammeComparisonSnapshot(
            isActive: true,
            isReady: incomingComparisonSelection == nil && programmeLoudnessMatcher.isReady,
            selection: incomingComparisonSelection ?? comparisonSelection
        )
    }

    public mutating func processInterleavedWithDiagnostics(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> EQTransitionRenderResult {
        let channels = max(channelCount, 1)
        let availableFrames = min(max(frameCount, 0), samples.count / channels)
        guard availableFrames > 0 else {
            return EQTransitionRenderResult(programmeComparison: programmeComparisonSnapshot)
        }
        if channels == self.channelCount, availableFrames * channels <= alternateSamples.count {
            if incomingProcessor != nil {
                return processPendingTransition(samples, frameCount: availableFrames, channelCount: channels)
            }
            if comparesActiveProcessor {
                return processProgrammeComparison(samples, frameCount: availableFrames, channelCount: channels)
            }
        }
        return renderActive(samples, frameCount: availableFrames, channelCount: channels)
    }

    private mutating func renderActive(
        _ samples: UnsafeMutableBufferPointer<Float>, frameCount: Int, channelCount: Int
    ) -> EQTransitionRenderResult {
        let rendered = activeProcessor.renderProtected(samples, frameCount: frameCount, channelCount: channelCount)
        return EQTransitionRenderResult(
            saturatedSamples: rendered.saturatedSamples, programmeComparison: programmeComparisonSnapshot,
            workTiming: rendered.workTiming)
    }

    private mutating func processPendingTransition(
        _ samples: UnsafeMutableBufferPointer<Float>, frameCount: Int, channelCount: Int
    ) -> EQTransitionRenderResult {
        let warmup = min(warmupFramesRemaining, frameCount)
        let prefix = warmup + min(frameCount - warmup, blendFrameCount - blendedFrames)
        var result = processStandardTransition(samples, frameCount: prefix, channelCount: channelCount)
        guard prefix < frameCount else { return result }

        // The bank fade finished inside this buffer. Its successor owns the remaining samples.
        let suffix = UnsafeMutableBufferPointer(
            rebasing: samples[(prefix * channelCount)..<(frameCount * channelCount)])
        let remaining = frameCount - prefix
        let tail =
            comparesActiveProcessor
            ? processProgrammeComparison(suffix, frameCount: remaining, channelCount: channelCount)
            : renderActive(suffix, frameCount: remaining, channelCount: channelCount)
        result.saturatedSamples &+= tail.saturatedSamples
        result.workTiming.merge(tail.workTiming)
        result.programmeComparison = tail.programmeComparison
        return result
    }

    private mutating func processStandardTransition(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> EQTransitionRenderResult {
        let sampleCount = frameCount * channelCount
        var result = EQTransitionRenderResult()
        alternateSamples.withUnsafeMutableBufferPointer { alternateStorage in
            let alternate = UnsafeMutableBufferPointer(
                start: alternateStorage.baseAddress,
                count: sampleCount
            )
            alternate.baseAddress!.update(from: samples.baseAddress!, count: sampleCount)

            // Keep the last audible A/B mix through warm-up and fade. The alternate still holds
            // the original programme for Filters off until the incoming processor consumes it.
            let activeDiagnostics =
                comparesActiveProcessor
                ? activeProcessor.renderComparisonMix(
                    samples, original: UnsafeBufferPointer(alternate), frameCount: frameCount,
                    channelCount: channelCount,
                    referenceWeight: comparisonSelectionWeight, gains: programmeLoudnessMatcher.gains)
                : activeProcessor.processInterleavedLinearlyWithDiagnostics(
                    samples, frameCount: frameCount, channelCount: channelCount)

            let incomingDiagnostics = incomingProcessor!.processInterleavedLinearlyWithDiagnostics(
                alternate,
                frameCount: frameCount,
                channelCount: channelCount
            )
            var workTiming = activeDiagnostics.workTiming
            workTiming.merge(incomingDiagnostics.workTiming)

            let activeIsDry = activeProcessor.configuration.isBypassed
            let incomingIsDry = incomingProcessor?.configuration.isBypassed == true
            var saturated = activeDiagnostics.nonFiniteSamples &+ incomingDiagnostics.nonFiniteSamples
            let warmupFrames = min(warmupFramesRemaining, frameCount)
            warmupFramesRemaining -= warmupFrames
            if warmupFrames == frameCount {
                if !activeIsDry {
                    saturated &+= EQProcessor.protectInterleavedWithDiagnostics(
                        samples, frameCount: frameCount, channelCount: channelCount)
                }
                result = EQTransitionRenderResult(
                    saturatedSamples: saturated,
                    workTiming: workTiming
                )
                return
            }

            // A bypass fade mixes transparent dry samples with the protected wet output.
            if incomingIsDry && !activeIsDry {
                saturated &+= EQProcessor.protectInterleavedWithDiagnostics(
                    samples, frameCount: frameCount, channelCount: channelCount)
            } else if activeIsDry && !incomingIsDry {
                saturated &+= EQProcessor.protectInterleavedWithDiagnostics(
                    UnsafeMutableBufferPointer(rebasing: alternate[(warmupFrames * channelCount)...]),
                    frameCount: frameCount - warmupFrames, channelCount: channelCount)
            }

            let renderedBlendStartFrame = blendedFrames - warmupFrames
            var sampleIndex = warmupFrames * channelCount
            for frame in warmupFrames..<frameCount {
                let incomingWeight = EQTransitionRenderResult.blendWeight(
                    frame: renderedBlendStartFrame + frame, count: blendFrameCount)
                if incomingWeight == 1 {
                    for channel in 0..<channelCount {
                        samples[sampleIndex + channel] = alternate[sampleIndex + channel]
                    }
                } else if incomingWeight > 0 {
                    for channel in 0..<channelCount {
                        let oldSample = samples[sampleIndex + channel]
                        samples[sampleIndex + channel] =
                            oldSample + (alternate[sampleIndex + channel] - oldSample) * incomingWeight
                    }
                }
                sampleIndex += channelCount
            }
            blendedFrames += frameCount - warmupFrames
            if !activeIsDry && !incomingIsDry {
                saturated &+= EQProcessor.protectInterleavedWithDiagnostics(
                    samples, frameCount: frameCount, channelCount: channelCount)
            }

            result = EQTransitionRenderResult(
                saturatedSamples: saturated, blendStartFrame: renderedBlendStartFrame,
                blendFrameCount: blendFrameCount, workTiming: workTiming)
            guard blendedFrames >= blendFrameCount else { return }
            var retiredProcessor = incomingProcessor.take()!
            swap(&activeProcessor, &retiredProcessor)
            blendedFrames = 0
            result.completedTransition = true
            result.retiredProcessor = consume retiredProcessor
        }
        if result.completedTransition {
            comparesActiveProcessor = incomingComparisonSelection != nil
            if let selection = incomingComparisonSelection {
                incomingComparisonSelection = nil
                comparisonSelection = .equalized
                comparisonSelectionStartWeight = 0
                comparisonSelectionWeight = 0
                comparisonSelectionBlendedFrames = blendFrameCount
                selectActiveComparisonBranch(selection)
                programmeLoudnessMatcher.reset()
            }
        }
        result.programmeComparison = programmeComparisonSnapshot
        return result
    }

    private mutating func processProgrammeComparison(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channelCount: Int
    ) -> EQTransitionRenderResult {
        let sampleCount = frameCount * channelCount
        var result = EQTransitionRenderResult()
        alternateSamples.withUnsafeMutableBufferPointer { alternateStorage in
            let alternate = UnsafeMutableBufferPointer(
                start: alternateStorage.baseAddress,
                count: sampleCount
            )
            let referenceNonFinite = activeProcessor.forEachFiltersOffSample(
                in: UnsafeBufferPointer(samples), frameCount: frameCount, channelCount: channelCount
            ) { index, value in alternate[index] = value }
            let equalizedDiagnostics = activeProcessor.processInterleavedLinearlyWithDiagnostics(
                samples,
                frameCount: frameCount,
                channelCount: channelCount
            )
            let equalized = UnsafeBufferPointer(samples)
            let reference = UnsafeBufferPointer(alternate)
            var sampleIndex = 0
            for _ in 0..<frameCount {
                let match = programmeLoudnessMatcher.observeFrame(
                    equalized: equalized,
                    reference: reference,
                    sampleOffset: sampleIndex,
                    channelCount: channelCount
                )
                let selectionTarget: Float = comparisonSelection == .reference ? 1 : 0
                if comparisonSelectionBlendedFrames < blendFrameCount {
                    let progress = EQTransitionRenderResult.blendWeight(
                        frame: comparisonSelectionBlendedFrames, count: blendFrameCount)
                    comparisonSelectionWeight =
                        comparisonSelectionStartWeight + (selectionTarget - comparisonSelectionStartWeight) * progress
                    comparisonSelectionBlendedFrames += 1
                }
                if comparisonSelectionBlendedFrames >= blendFrameCount {
                    comparisonSelectionWeight = selectionTarget
                }
                for index in sampleIndex..<(sampleIndex + channelCount) {
                    switch comparisonSelectionWeight {
                    case 0:
                        samples[index] *= match.equalized
                    case 1:
                        samples[index] = alternate[index] * match.reference
                    default:
                        let equalized = samples[index] * match.equalized
                        let reference = alternate[index] * match.reference
                        samples[index] =
                            equalized * (1 - comparisonSelectionWeight) + reference * comparisonSelectionWeight
                    }
                }
                sampleIndex += channelCount
            }

            result = EQTransitionRenderResult(
                saturatedSamples: equalizedDiagnostics.nonFiniteSamples
                    &+ referenceNonFinite
                    &+ EQProcessor.protectInterleavedWithDiagnostics(
                        samples, frameCount: frameCount, channelCount: channelCount),
                workTiming: equalizedDiagnostics.workTiming
            )
        }
        result.programmeComparison = programmeComparisonSnapshot
        return result
    }
}
