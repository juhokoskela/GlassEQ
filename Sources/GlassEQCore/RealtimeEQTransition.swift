/// Move the retired processor into off-thread reclamation before leaving the callback.
public struct EQTransitionRenderResult: ~Copyable, Sendable {
    public var saturatedSamples: UInt64
    public var completedTransition: Bool
    public var retiredProcessor: EQProcessor?
    /// Blend frame at the start of this buffer. A negative value counts down the remaining warm-up.
    public var blendStartFrame: Int?
    public var blendFrameCount: Int
    @usableFromInline var blendStep = 1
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
        let offset = max(frameOffset, 0) * blendStep
        let (frame, overflow) = blendStartFrame.addingReportingOverflow(offset)
        return overflow ? (blendStep > 0 ? 1 : 0) : Self.blendWeight(frame: frame, count: blendFrameCount)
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

private struct ComparisonBranchFade {
    private(set) var selection = EQProgrammeComparisonSelection.equalized
    private(set) var weight: Float = 0
    private var startWeight: Float = 0
    private var nextFadeFrame: Int?

    var usesReference: Bool { weight != 0 || selection == .reference }

    func remainingFadeFrames(outOf count: Int) -> Int { nextFadeFrame.map { count - $0 } ?? 0 }

    mutating func select(_ selection: EQProgrammeComparisonSelection, immediately: Bool = false) {
        guard selection != self.selection else { return }
        self.selection = selection
        let target: Float = selection == .reference ? 1 : 0
        if immediately || weight == target {
            weight = target
            nextFadeFrame = nil
        } else {
            startWeight = weight
            nextFadeFrame = 0
        }
    }

    mutating func advance(fadeFrames: Int) {
        guard let frame = nextFadeFrame else { return }
        let target: Float = selection == .reference ? 1 : 0
        if frame + 1 == fadeFrames {
            weight = target
            nextFadeFrame = nil
        } else {
            let progress = EQTransitionRenderResult.blendWeight(frame: frame, count: fadeFrames)
            weight = startWeight + (target - startWeight) * progress
            nextFadeFrame = frame + 1
        }
    }

    func mix(equalized: Float, reference: Float, gains: ProgrammeLoudnessGains) -> Float {
        switch weight {
        case 0: equalized * gains.equalized
        case 1: reference * gains.reference
        default: (equalized * gains.equalized) * (1 - weight) + (reference * gains.reference) * weight
        }
    }
}

public struct RealtimeEQTransition: ~Copyable, Sendable {
    public static let defaultWarmupSeconds = 0.020
    public static let defaultBlendSeconds = 0.010

    private var activeProcessor: EQProcessor
    private var incomingProcessor: EQProcessor?
    // The incoming bank can start a new comparison while the active bank is leaving its comparison.
    private var comparesActiveProcessor = false
    private var incomingComparison: ComparisonBranchFade?
    private var comparison = ComparisonBranchFade()
    private var alternateSamples: [Float]
    private let channelCount: Int
    private let maximumFrameCount: Int
    private let warmupFrameCount: Int
    private let blendFrameCount: Int
    private var warmupFramesRemaining = 0
    private var blendedFrames = 0
    private enum EntryDestination { case comparison, incumbent, appliedProfile }
    private var entryDestination = EntryDestination.comparison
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
        self.maximumFrameCount = max(maximumFrameCount, 1)
        self.warmupFrameCount = max(Int((validSampleRate * validWarmup).rounded()), 0)
        self.blendFrameCount = max(Int((validSampleRate * validBlend).rounded()), 1)
        // The extra span preserves the incoming Filters off signal only for the audible bank fade.
        let referenceFrames = min(self.maximumFrameCount, self.blendFrameCount)
        self.alternateSamples = Array(
            repeating: 0, count: (self.maximumFrameCount + referenceFrames) * self.channelCount)
        self.programmeLoudnessMatcher = RealtimeProgrammeLoudnessMatcher(
            sampleRate: validSampleRate,
            channelCount: self.channelCount
        )
    }

    public var isTransitioning: Bool {
        incomingProcessor != nil
    }

    package var isEnteringComparison: Bool { incomingComparison != nil && entryDestination != .appliedProfile }

    package mutating func reverseComparisonEntry() {
        precondition(isEnteringComparison && !canWithdrawIncomingComparison && blendedFrames > 0)
        // Keep the incumbent's mix frozen until the queued replacement owns the next transition.
        entryDestination = .incumbent
    }

    package mutating func applyIncomingComparison() {
        precondition(isEnteringComparison)
        if entryDestination == .incumbent, blendedFrames == 1, incomingComparison?.usesReference == true {
            // The rewind's next sample has zero incoming weight. Resume from that endpoint
            // so changing from Filters off to EQ cannot step or fade the cancelled branch back in.
            blendedFrames = 0
        }
        entryDestination = .appliedProfile
        if blendedFrames <= 1 || incomingComparison?.usesReference == false {
            incomingComparison = nil
        } else {
            incomingComparison?.select(.equalized)
        }
    }

    package var canWithdrawIncomingComparison: Bool {
        // The first blend sample still has zero incoming weight.
        incomingComparison != nil && entryDestination == .comparison && blendedFrames <= 1
    }

    /// Returns the unheard bank to its publication slot for off-thread reclamation.
    package mutating func withdrawIncomingComparison(into slot: inout EQProcessor?) {
        precondition(canWithdrawIncomingComparison && slot == nil)
        incomingComparison = nil
        swap(&slot, &incomingProcessor)
    }

    public var isProgrammeComparisonActive: Bool {
        comparesActiveProcessor || incomingComparison != nil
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
        entryDestination = .comparison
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
        incomingComparison = ComparisonBranchFade()
        return true
    }

    public mutating func setProgrammeComparisonSelection(
        _ selection: EQProgrammeComparisonSelection
    ) {
        guard entryDestination == .comparison else { return }
        if var incoming = incomingComparison {
            incoming.select(selection, immediately: canWithdrawIncomingComparison)
            incomingComparison = incoming
        } else if comparesActiveProcessor, incomingProcessor == nil {
            comparison.select(selection)
        }
    }

    public var programmeComparisonSnapshot: EQProgrammeComparisonSnapshot {
        guard isProgrammeComparisonActive else {
            return EQProgrammeComparisonSnapshot()
        }
        return EQProgrammeComparisonSnapshot(
            isActive: true,
            isReady: incomingProcessor == nil && programmeLoudnessMatcher.isReady,
            selection: incomingComparison?.selection ?? comparison.selection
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
        if channels == self.channelCount, availableFrames <= maximumFrameCount {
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
        let fadeFrames: Int
        switch entryDestination {
        case .incumbent: fadeFrames = blendedFrames
        case .comparison: fadeFrames = blendFrameCount - blendedFrames
        case .appliedProfile:
            // An audible Filters off branch can still be fading to EQ when the bank reaches full weight.
            fadeFrames = max(
                blendFrameCount - blendedFrames, incomingComparison?.remainingFadeFrames(outOf: blendFrameCount) ?? 0)
        }
        let prefix = warmup + min(frameCount - warmup, fadeFrames)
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
                    referenceWeight: comparison.weight, gains: programmeLoudnessMatcher.gains)
                : activeProcessor.processInterleavedLinearlyWithDiagnostics(
                    samples, frameCount: frameCount, channelCount: channelCount)

            let warmupFrames = min(warmupFramesRemaining, frameCount)
            let fadeSampleStart = warmupFrames * channelCount
            let referenceStart = maximumFrameCount * channelCount
            let reference = UnsafeMutableBufferPointer(
                rebasing: alternateStorage[referenceStart..<(referenceStart + sampleCount - fadeSampleStart)])
            var referenceNonFinite: UInt64 = 0
            let mixIncomingReference = incomingComparison?.usesReference == true && !reference.isEmpty
            if mixIncomingReference {
                let fadeInput = UnsafeBufferPointer(rebasing: UnsafeBufferPointer(alternate)[fadeSampleStart...])
                referenceNonFinite = incomingProcessor!.forEachFiltersOffSample(
                    in: fadeInput, frameCount: frameCount - warmupFrames, channelCount: channelCount
                ) { index, value in reference[index] = value }
            }
            let incomingDiagnostics = incomingProcessor!.processInterleavedLinearlyWithDiagnostics(
                alternate, frameCount: frameCount, channelCount: channelCount)
            if mixIncomingReference {
                var branch = incomingComparison!
                for frame in warmupFrames..<frameCount {
                    if entryDestination != .incumbent { branch.advance(fadeFrames: blendFrameCount) }
                    for index in (frame * channelCount)..<((frame + 1) * channelCount) {
                        alternate[index] = branch.mix(
                            equalized: alternate[index], reference: reference[index - fadeSampleStart], gains: .init())
                    }
                }
                incomingComparison = branch
            }
            var workTiming = activeDiagnostics.workTiming
            workTiming.merge(incomingDiagnostics.workTiming)

            let activeIsDry = activeProcessor.configuration.isBypassed
            let incomingIsDry = incomingProcessor?.configuration.isBypassed == true
            var saturated =
                activeDiagnostics.nonFiniteSamples &+ incomingDiagnostics.nonFiniteSamples &+ referenceNonFinite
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

            let step = entryDestination == .incumbent ? -1 : 1
            let renderedBlendStartFrame =
                entryDestination == .incumbent ? blendedFrames - 1 : blendedFrames - warmupFrames
            var sampleIndex = warmupFrames * channelCount
            for frame in warmupFrames..<frameCount {
                let incomingWeight = EQTransitionRenderResult.blendWeight(
                    frame: renderedBlendStartFrame + step * frame, count: blendFrameCount)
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
            blendedFrames += step * (frameCount - warmupFrames)
            if !activeIsDry && !incomingIsDry {
                saturated &+= EQProcessor.protectInterleavedWithDiagnostics(
                    samples, frameCount: frameCount, channelCount: channelCount)
            }

            result = EQTransitionRenderResult(
                saturatedSamples: saturated, blendStartFrame: renderedBlendStartFrame,
                blendFrameCount: blendFrameCount, workTiming: workTiming)
            result.blendStep = step
        }
        finishRenderedBlend(into: &result)
        result.programmeComparison = programmeComparisonSnapshot
        return result
    }

    private mutating func finishRenderedBlend(into result: inout EQTransitionRenderResult) {
        if entryDestination == .incumbent {
            if blendedFrames == 0 {
                incomingComparison = nil
                result.retiredProcessor = incomingProcessor.take()
            }
            return
        }
        guard blendedFrames >= blendFrameCount else { return }
        if entryDestination == .appliedProfile {
            guard incomingComparison?.usesReference != true else { return }
            incomingComparison = nil
        }
        var retired = incomingProcessor.take()!
        swap(&activeProcessor, &retired)
        result.retiredProcessor = consume retired
        result.completedTransition = true
        blendedFrames = 0
        entryDestination = .comparison
        comparesActiveProcessor = incomingComparison != nil
        if let incomingComparison {
            comparison = incomingComparison
            self.incomingComparison = nil
            programmeLoudnessMatcher.reset()
        }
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
            let diagnostics: EQLinearRenderDiagnostics
            if entryDestination == .incumbent {
                alternate.baseAddress!.update(from: samples.baseAddress!, count: sampleCount)
                diagnostics = activeProcessor.renderComparisonMix(
                    samples, original: UnsafeBufferPointer(alternate), frameCount: frameCount,
                    channelCount: channelCount, referenceWeight: comparison.weight,
                    gains: programmeLoudnessMatcher.gains)
            } else {
                let referenceNonFinite = activeProcessor.forEachFiltersOffSample(
                    in: UnsafeBufferPointer(samples), frameCount: frameCount, channelCount: channelCount
                ) { index, value in alternate[index] = value }
                var linear = activeProcessor.processInterleavedLinearlyWithDiagnostics(
                    samples, frameCount: frameCount, channelCount: channelCount)
                linear.nonFiniteSamples &+= referenceNonFinite
                diagnostics = linear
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
                    comparison.advance(fadeFrames: blendFrameCount)
                    for index in sampleIndex..<(sampleIndex + channelCount) {
                        samples[index] = comparison.mix(
                            equalized: samples[index], reference: alternate[index], gains: match)
                    }
                    sampleIndex += channelCount
                }
            }

            result = EQTransitionRenderResult(
                saturatedSamples: diagnostics.nonFiniteSamples
                    &+ EQProcessor.protectInterleavedWithDiagnostics(
                        samples, frameCount: frameCount, channelCount: channelCount),
                workTiming: diagnostics.workTiming
            )
        }
        result.programmeComparison = programmeComparisonSnapshot
        return result
    }
}
