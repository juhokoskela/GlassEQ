import Accelerate
import Darwin

enum HybridConvolverError: Error, Equatable, Sendable {
    case invalidImpulseResponse
    case sampleRateMismatch(source: Double, destination: Double)
    case transformSetupFailed
}

struct PreparedConvolutionKernel: Sendable {
    static let tapCount = MinimumPhaseFIRCompiler.tapCount
    static let directTapCount = 512
    static let tailPartitionFrames = 256
    static let transformFrames = tailPartitionFrames * 2
    static let packedBinCount = transformFrames / 2

    let tailPartitionCount: Int
    let directCoefficientsReversed: [Float]
    let tailSpectrumReal: [Float]
    let tailSpectrumImaginary: [Float]
    // Only kernels with a tail collect input blocks and start FFT jobs.
    fileprivate let transform: RealFloatDFTSetup?

    init(impulseResponse: [Float]) throws {
        guard !impulseResponse.isEmpty,
            impulseResponse.count <= Self.tapCount,
            impulseResponse.allSatisfy(\.isFinite)
        else {
            throw HybridConvolverError.invalidImpulseResponse
        }

        let tapCount = (impulseResponse.lastIndex { $0 != 0 } ?? 0) + 1
        let directCount = min(tapCount, Self.directTapCount)
        self.directCoefficientsReversed = Array(impulseResponse.prefix(directCount).reversed())
        let tailFrames = tapCount - directCount
        self.tailPartitionCount = (tailFrames + Self.tailPartitionFrames - 1) / Self.tailPartitionFrames
        guard tailPartitionCount > 0 else {
            self.transform = nil
            self.tailSpectrumReal = []
            self.tailSpectrumImaginary = []
            return
        }

        var padded = [Float](repeating: 0, count: directCount + tailPartitionCount * Self.tailPartitionFrames)
        padded.replaceSubrange(0..<tapCount, with: impulseResponse.prefix(tapCount))
        let setup = try RealFloatDFTSetup()
        self.transform = setup
        var spectrumReal = [Float](
            repeating: 0,
            count: tailPartitionCount * Self.packedBinCount
        )
        var spectrumImaginary = spectrumReal
        var inputEven = [Float](repeating: 0, count: Self.packedBinCount)
        var inputOdd = inputEven
        var outputReal = inputEven
        var outputImaginary = inputEven

        for partition in 0..<tailPartitionCount {
            let sourceStart = Self.directTapCount + partition * Self.tailPartitionFrames
            let destinationStart = partition * Self.packedBinCount
            padded.withUnsafeBufferPointer { source in
                inputEven.withUnsafeMutableBufferPointer { even in
                    inputOdd.withUnsafeMutableBufferPointer { odd in
                        outputReal.withUnsafeMutableBufferPointer { tempReal in
                            outputImaginary.withUnsafeMutableBufferPointer { tempImag in
                                spectrumReal.withUnsafeMutableBufferPointer { destReal in
                                    spectrumImaginary.withUnsafeMutableBufferPointer { destImag in
                                        setup.forwardHalfPadded(
                                            source: UnsafeBufferPointer(
                                                rebasing: source[sourceStart..<(sourceStart + Self.tailPartitionFrames)]
                                            ),
                                            even: even, odd: odd, tempReal: tempReal, tempImaginary: tempImag,
                                            destinationReal: destReal, destinationImaginary: destImag,
                                            destinationStart: destinationStart
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        self.tailSpectrumReal = spectrumReal
        self.tailSpectrumImaginary = spectrumImaginary
    }
}

struct RealtimeHybridConvolver: ~Copyable, Sendable {
    private static let outputRingFrames = 1_024
    private static let outputRingMask = outputRingFrames - 1
    private static let inverseGuardFrames = 16
    private static let partitionWorkFrames =
        PreparedConvolutionKernel.tailPartitionFrames
        - inverseGuardFrames

    private let kernel: PreparedConvolutionKernel
    private var scratch: ConvolutionScratch
    private var directHistory: InlineArray<1024, Float> = .init(repeating: 0)
    private var directWriteIndex = 0
    private var tailInputBlock: InlineArray<256, Float> = .init(repeating: 0)
    private var tailInputCount = 0
    private var inputSpectrumWriteIndex = -1
    private var tailOverlap: InlineArray<256, Float> = .init(repeating: 0)
    private var tailOutputRing: InlineArray<1024, Float> = .init(repeating: 0)
    private var jobActive = false
    private var jobNextPartition = 0
    private var jobWorkNumerator = 0
    private var jobDueFrame: Int64 = 0
    private var absoluteFrame: Int64 = 0

    init(kernel: PreparedConvolutionKernel, prewarm: Bool = true) {
        self.kernel = kernel
        self.scratch = ConvolutionScratch(partitionCount: kernel.tailPartitionCount)
        precondition(directHistory.count == PreparedConvolutionKernel.directTapCount * 2)
        precondition(tailInputBlock.count == PreparedConvolutionKernel.tailPartitionFrames)
        precondition(tailOverlap.count == PreparedConvolutionKernel.tailPartitionFrames)
        precondition(tailOutputRing.count == Self.outputRingFrames)
        if prewarm {
            prewarmAndReset()
        }
    }

    mutating func processSample(_ rawInput: Float) -> (
        sample: Float,
        encounteredNonFinite: Bool
    ) {
        let sample = processHead(rawInput)
        var unusedTiming = EQRenderWorkTiming()
        _ = advanceTailJob(frameCount: 1, timing: &unusedTiming)
        absoluteFrame += 1
        if tailInputCount == PreparedConvolutionKernel.tailPartitionFrames { beginTailJob() }
        return sample
    }

    private mutating func processHead(_ rawInput: Float) -> (sample: Float, encounteredNonFinite: Bool) {
        let encounteredNonFinite = !rawInput.isFinite
        let input = encounteredNonFinite ? 0 : rawInput
        let outputRingIndex = Int(absoluteFrame) & Self.outputRingMask
        let tailOutput = tailOutputRing[outputRingIndex]
        tailOutputRing[outputRingIndex] = 0

        directHistory[directWriteIndex] = input
        directHistory[directWriteIndex + PreparedConvolutionKernel.directTapCount] = input
        let directCount = kernel.directCoefficientsReversed.count
        let historyStart = directWriteIndex + 1 + (PreparedConvolutionKernel.directTapCount - directCount)
        var directOutput: Float = 0
        kernel.directCoefficientsReversed.withUnsafeBufferPointer { coefficients in
            directHistory.span.withUnsafeBufferPointer { history in
                vDSP_dotpr(
                    coefficients.baseAddress!,
                    1,
                    history.baseAddress! + historyStart,
                    1,
                    &directOutput,
                    vDSP_Length(directCount)
                )
            }
        }
        directWriteIndex =
            (directWriteIndex + 1)
            & (PreparedConvolutionKernel.directTapCount - 1)

        if kernel.tailPartitionCount > 0 {
            tailInputBlock[tailInputCount] = input
            tailInputCount += 1
        }
        let output = directOutput + tailOutput
        return (output.isFinite ? output : 0, encounteredNonFinite || !output.isFinite)
    }

    mutating func processInterleavedChannel(
        _ samples: UnsafeMutableBufferPointer<Float>,
        frameCount: Int,
        channel: Int,
        channelCount: Int,
        preampLinearGain: Float
    ) -> EQLinearRenderDiagnostics {
        guard channel >= 0,
            channel < channelCount,
            frameCount > 0
        else {
            return EQLinearRenderDiagnostics()
        }

        var diagnostics = EQLinearRenderDiagnostics()
        var renderedFrames = 0
        while renderedFrames < frameCount {
            let segmentFrames = min(
                frameCount - renderedFrames,
                PreparedConvolutionKernel.tailPartitionFrames - tailInputCount
            )

            let tailAdvanceStart = mach_absolute_time()
            let didTailWork = advanceTailJob(frameCount: segmentFrames, timing: &diagnostics.workTiming)
            let directHeadStart = mach_absolute_time()
            if didTailWork {
                diagnostics.workTiming.tailScheduledWorkHostTicks &+=
                    directHeadStart &- tailAdvanceStart
            }

            var sampleIndex = channel + renderedFrames * channelCount
            for _ in 0..<segmentFrames {
                let result = processHead(samples[sampleIndex] * preampLinearGain)
                absoluteFrame += 1
                samples[sampleIndex] = result.sample
                if result.encounteredNonFinite { diagnostics.nonFiniteSamples += 1 }
                sampleIndex += channelCount
            }
            let directHeadEnd = mach_absolute_time()
            diagnostics.workTiming.directHeadHostTicks &+= directHeadEnd &- directHeadStart

            if tailInputCount == PreparedConvolutionKernel.tailPartitionFrames {
                let tailBeginStart = mach_absolute_time()
                beginTailJob()
                diagnostics.workTiming.tailScheduledWorkHostTicks &+=
                    mach_absolute_time() &- tailBeginStart
            }
            renderedFrames += segmentFrames
        }
        return diagnostics
    }

    mutating func reset() {
        scratch.reset()
        directHistory = .init(repeating: 0)
        directWriteIndex = 0
        tailInputBlock = .init(repeating: 0)
        tailInputCount = 0
        inputSpectrumWriteIndex = -1
        tailOverlap = .init(repeating: 0)
        tailOutputRing = .init(repeating: 0)
        jobActive = false
        jobNextPartition = 0
        jobWorkNumerator = 0
        jobDueFrame = 0
        absoluteFrame = 0
    }

    private mutating func prewarmAndReset() {
        let frames = kernel.tailPartitionCount == 0 ? 1 : PreparedConvolutionKernel.tailPartitionFrames * 3
        for _ in 0..<frames {
            _ = processSample(0)
        }
        reset()
    }

    private mutating func advanceTailJob(
        frameCount: Int,
        timing: inout EQRenderWorkTiming
    ) -> Bool {
        guard jobActive else {
            return false
        }

        jobWorkNumerator += kernel.tailPartitionCount * frameCount
        var didWork = false
        while jobWorkNumerator >= Self.partitionWorkFrames,
            jobNextPartition < kernel.tailPartitionCount
        {
            jobWorkNumerator -= Self.partitionWorkFrames
            accumulateTailPartition(jobNextPartition)
            jobNextPartition += 1
            didWork = true
        }

        if jobNextPartition == kernel.tailPartitionCount {
            finishTailJob()
            let slackFrames = jobDueFrame - (absoluteFrame + Int64(frameCount))
            timing.merge(
                EQRenderWorkTiming(
                    tailCompletionObservations: 1,
                    minimumTailCompletionSlackFrames: max(Int(slackFrames), 0),
                    tailDeadlineMisses: slackFrames < 0 ? 1 : 0
                ))
            return true
        }
        return didWork
    }

    private mutating func beginTailJob() {
        precondition(!jobActive)
        tailInputCount = 0
        inputSpectrumWriteIndex += 1
        if inputSpectrumWriteIndex == kernel.tailPartitionCount { inputSpectrumWriteIndex = 0 }
        let destinationStart =
            inputSpectrumWriteIndex
            * PreparedConvolutionKernel.packedBinCount
        tailInputBlock.span.withUnsafeBufferPointer { source in
            kernel.transform!.forwardHalfPadded(
                source: source,
                even: scratch.fftInputEven, odd: scratch.fftInputOdd,
                tempReal: scratch.fftOutputReal, tempImaginary: scratch.fftOutputImaginary,
                destinationReal: scratch.inputSpectrumReal, destinationImaginary: scratch.inputSpectrumImaginary,
                destinationStart: destinationStart
            )
        }

        scratch.accumulatorReal.update(repeating: 0)
        scratch.accumulatorImaginary.update(repeating: 0)
        jobActive = true
        jobNextPartition = 0
        jobWorkNumerator = 0
        jobDueFrame = absoluteFrame + Int64(PreparedConvolutionKernel.tailPartitionFrames)
    }

    private mutating func accumulateTailPartition(_ partition: Int) {
        let offset = inputSpectrumWriteIndex - partition
        let spectrumIndex = offset >= 0 ? offset : offset + kernel.tailPartitionCount
        let inputStart = spectrumIndex * PreparedConvolutionKernel.packedBinCount
        let kernelStart = partition * PreparedConvolutionKernel.packedBinCount

        scratch.accumulatorReal[0] +=
            scratch.inputSpectrumReal[inputStart]
            * kernel.tailSpectrumReal[kernelStart]
        scratch.accumulatorImaginary[0] +=
            scratch.inputSpectrumImaginary[inputStart]
            * kernel.tailSpectrumImaginary[kernelStart]
        kernel.tailSpectrumReal.withUnsafeBufferPointer { kernelReal in
            kernel.tailSpectrumImaginary.withUnsafeBufferPointer { kernelImaginary in
                var input = DSPSplitComplex(
                    realp: scratch.inputSpectrumReal.baseAddress! + inputStart + 1,
                    imagp: scratch.inputSpectrumImaginary.baseAddress! + inputStart + 1
                )
                var coefficients = DSPSplitComplex(
                    realp: .init(mutating: kernelReal.baseAddress! + kernelStart + 1),
                    imagp: .init(mutating: kernelImaginary.baseAddress! + kernelStart + 1)
                )
                var accumulator = DSPSplitComplex(
                    realp: scratch.accumulatorReal.baseAddress! + 1,
                    imagp: scratch.accumulatorImaginary.baseAddress! + 1
                )
                vDSP_zvma(
                    &input, 1, &coefficients, 1, &accumulator, 1, &accumulator, 1,
                    vDSP_Length(PreparedConvolutionKernel.packedBinCount - 1)
                )
            }
        }
    }

    private mutating func finishTailJob() {
        kernel.transform!.inverse(
            real: UnsafeBufferPointer(scratch.accumulatorReal),
            imaginary: UnsafeBufferPointer(scratch.accumulatorImaginary),
            outputEven: scratch.inverseOutputEven,
            outputOdd: scratch.inverseOutputOdd
        )
        let scale = 1 / Float(PreparedConvolutionKernel.transformFrames)
        for frame in 0..<PreparedConvolutionKernel.tailPartitionFrames {
            let firstHalfSample = unpackedInverseSample(frame) * scale
            let secondHalfSample =
                unpackedInverseSample(
                    frame + PreparedConvolutionKernel.tailPartitionFrames
                ) * scale
            let outputIndex = Int(jobDueFrame + Int64(frame)) & Self.outputRingMask
            tailOutputRing[outputIndex] = firstHalfSample + tailOverlap[frame]
            tailOverlap[frame] = secondHalfSample
        }
        jobActive = false
        jobWorkNumerator = 0
    }

    private func unpackedInverseSample(_ frame: Int) -> Float {
        let pair = frame / 2
        return frame.isMultiple(of: 2)
            ? scratch.inverseOutputEven[pair]
            : scratch.inverseOutputOdd[pair]
    }
}

// Accelerate permits concurrent execution of shared setups, but not creation or destruction
// while any sharing setup executes. Both setups are created before publication and stay owned
// together through each call. Their owner must be reclaimed outside the render callback.
private final class RealFloatDFTSetup: @unchecked Sendable {
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup

    init() throws {
        let length = vDSP_Length(PreparedConvolutionKernel.transformFrames)
        guard let forwardSetup = vDSP_DFT_zrop_CreateSetup(nil, length, .FORWARD) else {
            throw HybridConvolverError.transformSetupFailed
        }
        guard
            let inverseSetup = vDSP_DFT_zrop_CreateSetup(
                forwardSetup,
                length,
                .INVERSE
            )
        else {
            vDSP_DFT_DestroySetup(forwardSetup)
            throw HybridConvolverError.transformSetupFailed
        }
        self.forwardSetup = forwardSetup
        self.inverseSetup = inverseSetup
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    func forwardHalfPadded(
        source: UnsafeBufferPointer<Float>,
        even: UnsafeMutableBufferPointer<Float>,
        odd: UnsafeMutableBufferPointer<Float>,
        tempReal: UnsafeMutableBufferPointer<Float>,
        tempImaginary: UnsafeMutableBufferPointer<Float>,
        destinationReal: UnsafeMutableBufferPointer<Float>,
        destinationImaginary: UnsafeMutableBufferPointer<Float>,
        destinationStart: Int
    ) {
        let activePairs = PreparedConvolutionKernel.tailPartitionFrames / 2
        for pair in 0..<activePairs {
            even[pair] = source[pair * 2]
            odd[pair] = source[pair * 2 + 1]
        }
        for pair in activePairs..<PreparedConvolutionKernel.packedBinCount {
            even[pair] = 0
            odd[pair] = 0
        }
        vDSP_DFT_Execute(
            forwardSetup, even.baseAddress!, odd.baseAddress!,
            tempReal.baseAddress!, tempImaginary.baseAddress!
        )
        for bin in 0..<PreparedConvolutionKernel.packedBinCount {
            destinationReal[destinationStart + bin] = tempReal[bin] * 0.5
            destinationImaginary[destinationStart + bin] = tempImaginary[bin] * 0.5
        }
    }

    func inverse(
        real: UnsafeBufferPointer<Float>,
        imaginary: UnsafeBufferPointer<Float>,
        outputEven: UnsafeMutableBufferPointer<Float>,
        outputOdd: UnsafeMutableBufferPointer<Float>
    ) {
        vDSP_DFT_Execute(
            inverseSetup, real.baseAddress!, imaginary.baseAddress!,
            outputEven.baseAddress!, outputOdd.baseAddress!
        )
    }
}

// The noncopyable convolver exclusively owns this allocation. Region views stay within its
// mutating render methods; neither the pointers nor their storage are shared with another bank.
// Optimized clients reference this metadata when destroying the convolver.
@usableFromInline
struct ConvolutionScratch: ~Copyable, @unchecked Sendable {
    private let storage: UnsafeMutableBufferPointer<Float>
    let fftInputEven: UnsafeMutableBufferPointer<Float>
    let fftInputOdd: UnsafeMutableBufferPointer<Float>
    let fftOutputReal: UnsafeMutableBufferPointer<Float>
    let fftOutputImaginary: UnsafeMutableBufferPointer<Float>
    let inputSpectrumReal: UnsafeMutableBufferPointer<Float>
    let inputSpectrumImaginary: UnsafeMutableBufferPointer<Float>
    let accumulatorReal: UnsafeMutableBufferPointer<Float>
    let accumulatorImaginary: UnsafeMutableBufferPointer<Float>
    let inverseOutputEven: UnsafeMutableBufferPointer<Float>
    let inverseOutputOdd: UnsafeMutableBufferPointer<Float>

    init(partitionCount: Int) {
        let bins = partitionCount > 0 ? PreparedConvolutionKernel.packedBinCount : 0
        let spectrumBins = partitionCount * bins
        let storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: 8 * bins + 2 * spectrumBins)
        storage.initialize(repeating: 0)
        var offset = 0
        func region(count: Int) -> UnsafeMutableBufferPointer<Float> {
            defer { offset += count }
            return UnsafeMutableBufferPointer(rebasing: storage[offset..<(offset + count)])
        }
        self.storage = storage
        self.fftInputEven = region(count: bins)
        self.fftInputOdd = region(count: bins)
        self.fftOutputReal = region(count: bins)
        self.fftOutputImaginary = region(count: bins)
        self.inputSpectrumReal = region(count: spectrumBins)
        self.inputSpectrumImaginary = region(count: spectrumBins)
        self.accumulatorReal = region(count: bins)
        self.accumulatorImaginary = region(count: bins)
        self.inverseOutputEven = region(count: bins)
        self.inverseOutputOdd = region(count: bins)
        precondition(offset == storage.count)
    }

    deinit {
        storage.deinitialize()
        storage.deallocate()
    }

    mutating func reset() {
        storage.update(repeating: 0)
    }
}
